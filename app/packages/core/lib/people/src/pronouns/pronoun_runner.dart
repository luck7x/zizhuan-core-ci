// "他 / 她和资料线索"的执行者（docs/person-views-plan.md §3，流程照按天抽关系的执行者）：领取 → 读快照 → 请求（每次实际请求前核对租约）
// → 核对 → 结构不对时返修一次 → 发布事务：重核租约与当天指纹，逐卡替换代词标注与资料线索、记下指纹、任务完成。
// 模型 = 识别模型；不设每日上限（同关系证据）。资料线索变成人物资料建议由 [syncProfileSuggestions] 做（每轮都看一遍，确认新人物后也能对上）。
import 'dart:async';
import 'dart:convert';

import '../../../infra/src/ai/envelope.dart';
import '../../../infra/src/db/store.dart';
import '../../../infra/src/jobs/job_queue.dart';
import '../../../infra/src/jobs/service_pause.dart';
import '../ai/person_network_model.dart';
import '../proof/pronoun_fixes.dart';
import '../proof/respell.dart' show ProofText;
import 'pronoun_answers.dart';
import 'pronoun_check.dart';
import 'pronoun_input.dart';
import 'pronoun_jobs.dart';
import 'pronoun_read.dart' show syncProfileSuggestions;

class _Lost implements Exception {}

class DayPronounsRunner {
  DayPronounsRunner(this.s, this.model, {required this.proofText, this.onSettled, this.renewEvery = const Duration(seconds: 20)}) : queue = dayPronounsQueue(s);

  /// 写错的"他 / 她"怎么改进正文（装配注入卡片命令）。
  final ProofText proofText;

  /// 这一天看完了（同一个事务里）：整理在等它的就开始（装配注入）。
  final Future<void> Function(Store s, String date)? onSettled;
  final Store s;
  final StructuredTaskModel? model;
  final KindJobQueue queue;
  final Duration renewEvery;

  Future<JobRunResult?> runNext() async {
    await syncProfileSuggestions(s);
    await enqueueDayPronouns(s);
    if (await servicePaused(s)) return null;
    final job = await queue.claim();
    if (job == null) return null;
    var lost = false, renewing = false;
    final timer = Timer.periodic(renewEvery, (_) async {
      if (lost || renewing) return;
      renewing = true;
      try {
        if (!await queue.renew(job)) lost = true;
      } catch (_) {
        lost = true;
      } finally {
        renewing = false;
      }
    });
    Future<bool> valid() async => !lost && await queue.holds(job);
    Future<JobRunResult> settle(String state, JobRunResult result, {String? error}) => s.tx(() async {
          if (!await valid()) return JobRunResult.lost;
          await queue.settle(job, state, error: error);
          return result;
        });
    try {
      final date = job['subject_id'] as String, input = await readPronounInput(s, date);
      if (input == null) {
        return await s.tx(() async {
          if (!await valid()) return JobRunResult.lost;
          await clearPronounDay(s, date);
          await queue.settle(job, 'done');
          return JobRunResult.done;
        });
      }
      if (input.hash != job['stage']) return await settle('cancelled', JobRunResult.superseded, error: 'content_changed');
      final m = model;
      if (m == null || !m.hasCredentials) return await settle('waiting_dependency', JobRunResult.waiting, error: 'credentials');
      Future<void> before() async {
        if (!await valid()) throw _Lost();
      }

      Future<JobRunResult?> failed(ProviderErrorKind? error) async {
        if (error == null) return null;
        if (const {ProviderErrorKind.auth, ProviderErrorKind.paymentRequired, ProviderErrorKind.blockedUserAgent}.contains(error)) {
          return s.tx(() async {
            if (!await valid()) return JobRunResult.lost;
            await markServicePaused(s, error.name);
            await queue.settle(job, 'waiting_dependency', error: error.name);
            return JobRunResult.waiting;
          });
        }
        return JobRunResult.values.byName(await queue.fail(job, error.name, permanent: error == ProviderErrorKind.badRequest));
      }

      final user = {'role': 'user', 'content': input.userMessage()};
      var reply = await m.request([user], beforeRequest: before);
      if (await failed(reply.error) case final r?) return r;
      var check = checkDayPronouns(reply.raw, input);
      if (check.structural.isNotEmpty && job['repair_used'] == 1) return JobRunResult.values.byName(await queue.fail(job, ProviderErrorKind.schemaViolation.name));
      var first = reply.raw;
      // 突然换了字的那几处：照原来的字再认一遍，对得上才换（没成就用第一遍的）
      if (check.structural.isEmpty) {
        if (oddSpots(input, check.pronouns) case final odd when odd.isNotEmpty) {
          final again = await m.request([{'role': 'user', 'content': input.userMessage(asWritten: true)}], beforeRequest: before);
          if (again.error == null) check = checkDayPronouns(first = takeSecond(first as Map, again.raw, odd, input), input);
        }
      }
      if (check.structural.isNotEmpty || (check.missing.isNotEmpty || check.clash.isNotEmpty || check.single.isNotEmpty) && job['repair_used'] != 1) {
        Future<void> beforeRepair() async {
          if (!await valid() || !await s.tx(() async => await valid() && await queue.markRepairUsed(job))) throw _Lost();
        }

        reply = await m.request([
          user,
          {'role': 'assistant', 'content': jsonEncode(first)},
          {'role': 'user', 'content': check.structural.isNotEmpty
              ? '上一次的输出没有通过校验，请修正后重新输出完整的 JSON。错误：\n${check.structural.map((e) => '- $e').join('\n')}'
              : [
                  if (check.missing.isNotEmpty) '这几号漏了：${check.missing.join('、')}。',
                  if (check.clash.isNotEmpty) '这几号填得不对：${check.clash.entries.map((e) => '${e.key} 填的是${e.value}').join('，')}。同一句里已经写了这个人的名字，这个 TA 是跟 TA 说话、见面的另一个人——可能是没有名字的（前男友、那个男的），照原文的称呼写；说不清就写 ?。',
                  if (check.single.isNotEmpty) '这几号是"TA们""TA俩"，说的是几个人，却只写了一个：${check.single.entries.map((e) => '${e.key} 填的是${e.value}').join('，')}。把每个人都写上，用顿号连起来。',
                  '同样的格式再输出一次，who 里只写这几号，talk、profile 写空数组。',
                ].join('\n')},
        ], beforeRequest: beforeRepair);
        final had = check.structural.isEmpty ? first : null;
        if (had == null || reply.error == null) {
          if (await failed(reply.error) case final r?) return r;
          check = checkDayPronouns(reply.raw, input, had: had); // 补来的和原来的合在一起；补问没成就用原来的，漏的记成不确定
          if (check.structural.isNotEmpty && had != null) check = checkDayPronouns(had, input);
        }
        if (check.structural.isNotEmpty) return JobRunResult.values.byName(await queue.fail(job, ProviderErrorKind.schemaViolation.name));
      }
      return await s.tx(() async {
        if (!await valid()) return JobRunResult.lost;
        final current = await readPronounInput(s, date);
        if (current == null || current.hash != input.hash) {
          await queue.settle(job, 'cancelled', error: 'content_changed');
          return JobRunResult.superseded;
        }
        for (final c in input.cards) {
          final said = await withAnswers(s, c.id, c.text, check.pronouns[c.id] ?? const []); // 用户答过的为准
          final (revision, refs) = await proofPronouns(s, proofText, input.archive, cardId: c.id, revision: c.revision, text: c.text, refs: said);
          await writeCardPronouns(s, c.id, revision, refs, check.profile[c.id] ?? const []);
        }
        // 改了字，卡片换了版本：按改好以后的样子记指纹，不为这几个字再请求一次
        await pronounDayDone(s, date, (await readPronounInput(s, date))?.hash ?? input.hash, m.model);
        await queue.settle(job, 'done');
        await syncProfileSuggestions(s);
        await onSettled?.call(s, date);
        return JobRunResult.done;
      });
    } on _Lost {
      return JobRunResult.lost;
    } catch (e) {
      final detail = '${e.runtimeType}: ${'$e'.split('\n').first}';
      return JobRunResult.values.byName(await queue.fail(job, 'internal: ${detail.length > 160 ? detail.substring(0, 160) : detail}'));
    } finally {
      timer.cancel();
    }
  }
}

/// 整卡替换一张卡的代词标注与资料线索（在调用方的事务里）。
Future<void> writeCardPronouns(Store s, String cardId, int revision, List<PronounRef> refs, List<ProfileHint> hints) async {
  await s.x('DELETE FROM card_pronouns WHERE card_id=?', [cardId]);
  await s.x('DELETE FROM card_person_profile WHERE card_id=?', [cardId]);
  for (final (i, r) in refs.indexed) {
    await s.x('INSERT INTO card_pronouns (card_id, ordinal, card_revision, at, written, person_id, name, note) VALUES (?,?,?,?,?,?,?,?)',
        [cardId, i, revision, r.at, r.written, r.personId, r.name, r.note]);
  }
  for (final (i, h) in hints.indexed) {
    await s.x('INSERT INTO card_person_profile (card_id, ordinal, card_revision, surface, field, value, quote) VALUES (?,?,?,?,?,?,?)',
        [cardId, i, revision, h.surface, h.field, h.value, h.quote]);
  }
}
