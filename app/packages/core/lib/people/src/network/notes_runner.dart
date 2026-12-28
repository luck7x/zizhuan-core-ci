// 每天读一遍的执行者（docs/autobiography-plan.md §7.2 N1；流程照挂大事的执行者）：领取 → 读快照与人物档案 → 请求（每次实际请求前核对租约）→
// 校验 → 结构不对时返修一次（预算持久化）→ 发布事务：重核租约与当天指纹，换掉这一天记下的事（内容一样的留原 id，用户划掉过的那张卡、
// 那一对不写回）、成功指纹、任务完成。每一对的来龙去脉由它自己的任务看记录变了没有。
// 用户 2026-12-14 定：不设每日上限，排队分批做。
import 'dart:async';
import 'dart:convert';

import '../../../infra/src/ai/envelope.dart';
import '../../../infra/src/db/store.dart';
import '../../../infra/src/jobs/job_queue.dart';
import '../../../infra/src/jobs/service_pause.dart';
import '../ai/person_network_assets.dart';
import '../ai/person_network_model.dart';
import '../knowledge/archive.dart';
import 'notes_check.dart';
import 'notes_input.dart';
import 'notes_jobs.dart';
import 'person_network.dart' show canonicalPeople;

class _Lost implements Exception {}

class DayNotesRunner {
  DayNotesRunner(this.s, this.model, {this.renewEvery = const Duration(seconds: 20)}) : queue = dayNotesQueue(s);
  final Store s;
  final StructuredTaskModel? model;
  final KindJobQueue queue;
  final Duration renewEvery;

  Future<JobRunResult?> runNext() async {
    await enqueueDayNotes(s);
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
      final date = job['subject_id'] as String, input = await readNotesInput(s, date);
      if (input == null) {
        return await s.tx(() async {
          if (!await valid()) return JobRunResult.lost;
          if (await readNotesInput(s, date) != null) {
            await queue.settle(job, 'cancelled', error: 'content_changed');
            return JobRunResult.superseded;
          }
          await clearNoteDay(s, date);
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

      final archive = await readArchive(s, include: input.people);
      await addCircles(s, archive);
      final user = {'role': 'user', 'content': input.userMessage(archive, before: await readBefore(s, date))};
      var reply = await m.request([user], beforeRequest: before);
      if (await failed(reply.error) case final r?) return r;
      var check = checkNotes(reply.raw, input, archive);
      if (check.structural.isNotEmpty && job['repair_used'] == 1) return JobRunResult.values.byName(await queue.fail(job, ProviderErrorKind.schemaViolation.name));
      if (check.structural.isNotEmpty || check.gaps.isNotEmpty && job['repair_used'] != 1) {
        final first = check;
        Future<void> beforeRepair() async {
          if (!await valid() || !await s.tx(() async => await valid() && await queue.markRepairUsed(job))) throw _Lost();
        }

        reply = await m.request([
          user,
          {'role': 'assistant', 'content': jsonEncode(reply.raw)},
          {'role': 'user', 'content': '上一次的输出没有通过校验，请修正后重新输出完整的 JSON。错误：\n${[...check.structural, ...check.gaps].take(8).map((e) => '- $e').join('\n')}'},
        ], beforeRequest: beforeRepair);
        if (first.structural.isNotEmpty || reply.error == null) {
          if (await failed(reply.error) case final r?) return r;
          check = checkNotes(reply.raw, input, archive);
          // 只是有漏的才再问的：第二次反而更差，就用第一次的
          if (first.structural.isEmpty && (check.structural.isNotEmpty || check.gaps.length > first.gaps.length || check.notes.length < first.notes.length ~/ 2)) check = first;
        }
        if (check.structural.isNotEmpty) return JobRunResult.values.byName(await queue.fail(job, ProviderErrorKind.schemaViolation.name));
      }
      return await _publish(job, input, check, m.model, valid);
    } on _Lost {
      return JobRunResult.lost;
    } catch (e) {
      final detail = '${e.runtimeType}: ${'$e'.split('\n').first}';
      return JobRunResult.values.byName(await queue.fail(job, 'internal: ${detail.length > 160 ? detail.substring(0, 160) : detail}'));
    } finally {
      timer.cancel();
    }
  }

  Future<JobRunResult> _publish(Row job, NotesInput input, ({List<DayNote> notes, List<String> structural, List<String> gaps, List<String> dropped}) check, String modelName, Future<bool> Function() valid) => s.tx(() async {
        if (!await valid()) return JobRunResult.lost;
        final current = await readNotesInput(s, input.date);
        if (current == null || current.hash != input.hash) {
          await queue.settle(job, 'cancelled', error: 'content_changed');
          return JobRunResult.superseded;
        }
        // 用户划掉过的：同一张卡、同一对人（合并后）不再写回，换个说法也不行
        final canon = await canonicalPeople(s);
        String struck(Object? card, Object? a, Object? b) => '$card|${pairKeyOf(canon[a] ?? a as String, canon[b] ?? b as String)}';
        final revoked = {
          for (final r in await s.q("SELECT card_id, a_person_id, b_person_id FROM notes WHERE about='pair' AND revoked_utc_ms IS NOT NULL"))
            struck(r['card_id'], r['a_person_id'], r['b_person_id']),
        };
        // 内容完全相同的旧记录原样留下（id 不变，那一对的来龙去脉就不用重写），其余整批替换
        const columns = ['card_id', 'about', 'a_person_id', 'b_person_id', 'kind', 'text', 'how', 'quote', 'with_json', 'weight', 'detail_json'];
        final old = {
          for (final r in await s.q('SELECT * FROM notes WHERE logical_date=? AND revoked_utc_ms IS NULL', [input.date]))
            jsonEncode([for (final c in columns) r[c]]): r['id'] as String,
        };
        final keep = <String>{};
        for (final n in check.notes) {
          if (n.about == 'pair' && revoked.contains(struck(n.cardId, n.a, n.b))) continue;
          final values = [n.cardId, n.about, n.a, n.b, n.kind, n.text, n.how, n.quote, jsonEncode(n.people), n.weight, jsonEncode(n.detail)];
          final kept = old[jsonEncode(values)];
          if (kept != null && keep.add(kept)) continue;
          await s.x('INSERT INTO notes (id, logical_date, ${columns.join(', ')}, created_utc_ms) VALUES (${List.filled(columns.length + 3, '?').join(',')})',
              [s.newId(), input.date, ...values, s.now]);
        }
        for (final id in old.values) {
          if (!keep.contains(id)) await s.x('DELETE FROM notes WHERE id=?', [id]);
        }
        await s.x(
          'INSERT INTO relation_days (logical_date,dirty_utc_ms,done_hash,done_utc_ms,prompt_version,model,dropped_json) VALUES (?,NULL,?,?,?,?,?) '
          'ON CONFLICT(logical_date) DO UPDATE SET dirty_utc_ms=NULL, done_hash=excluded.done_hash, done_utc_ms=excluded.done_utc_ms, '
          'prompt_version=excluded.prompt_version, model=excluded.model, dropped_json=excluded.dropped_json',
          [input.date, input.hash, s.now, dayNotesPromptVersion, modelName, jsonEncode([...check.dropped, ...check.gaps])],
        );
        await queue.settle(job, 'done');
        return JobRunResult.done;
      });
}
