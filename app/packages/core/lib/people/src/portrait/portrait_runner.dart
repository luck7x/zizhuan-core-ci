// 画像的执行者（2026-12-14；v3 与自画像见 docs/autobiography-plan.md §7.3）：每天读一遍、每一对的来龙去脉还有任务时先不领 → 领取 →
// 任务的人物是"我"就写自画像和一路走来，别的人写人物画像 → 读材料 → 自动任务且不该更新的直接收场 → 请求（每次实际请求前核对租约）→
// 校验 → 不对时返修一次（预算持久化）→ 逐句校对一遍（[proof]；校对没成就用校对前的）→ 发布事务：重核租约、人还在，整份替换、任务完成。请求期间内容又变了照样发布（存的是请求时的指纹，
// 下次批次会再判断）；一路走来在请求期间被用户改过的，这次不发布、重新排。
import 'dart:async';
import 'dart:convert';

import '../../../infra/src/ai/envelope.dart';
import '../../../infra/src/db/store.dart';
import '../../../infra/src/jobs/job_queue.dart';
import '../../../infra/src/jobs/service_pause.dart';
import '../ai/person_network_assets.dart';
import '../ai/person_network_model.dart';
import '../network/person_network.dart';
import 'portrait_check.dart';
import 'portrait_input.dart';
import 'portrait_jobs.dart';
import '../self/chapters.dart';
import '../self/self_check.dart';
import '../self/self_input.dart';

class _Lost implements Exception {}

class PersonPortraitRunner {
  PersonPortraitRunner(this.s, this.model, {this.selfModel, this.proof, this.selfProof, required this.tzName, this.renewEvery = const Duration(seconds: 20)})
      : queue = personPortraitQueue(s);
  final Store s;
  final StructuredTaskModel? model, selfModel; // 人物画像、自画像（同一个"画像模型"，提示词不同）
  final StructuredTaskModel? proof, selfProof; // 写完再逐句校对；没给就不校对
  final String tzName;
  final KindJobQueue queue;
  final Duration renewEvery;

  Future<JobRunResult?> runNext() async {
    if (await servicePaused(s) || await relationsPending(s)) return null;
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
      final personId = job['subject_id'] as String, force = job['stage'] == portraitForce, me = await isSelfPerson(s, personId);
      final task = me ? await _self(personId, force) : await _person(personId, force);
      if (task.done case final why?) return await settle(why == 'same' ? 'done' : 'cancelled', why == 'same' ? JobRunResult.done : JobRunResult.superseded, error: why == 'same' ? null : why);
      final m = me ? selfModel : model;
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

      final user = {'role': 'user', 'content': task.message};
      var reply = await m.request([user], beforeRequest: before);
      if (await failed(reply.error) case final r?) return r;
      var errors = task.check(reply.raw);
      if (errors.isNotEmpty) {
        if (job['repair_used'] == 1) return JobRunResult.values.byName(await queue.fail(job, ProviderErrorKind.schemaViolation.name));
        reply = await m.request([
          user,
          {'role': 'assistant', 'content': jsonEncode(reply.raw)},
          {'role': 'user', 'content': '上一次的输出没有通过校验，请修正后重新输出完整的 JSON。错误：\n${errors.map((e) => '- $e').join('\n')}'},
        ], beforeRequest: () async {
          if (!await valid() || !await s.tx(() async => await valid() && await queue.markRepairUsed(job))) throw _Lost();
        });
        if (await failed(reply.error) case final r?) return r;
        errors = task.check(reply.raw);
        if (errors.isNotEmpty) return JobRunResult.values.byName(await queue.fail(job, ProviderErrorKind.schemaViolation.name));
      }
      if (me ? selfProof : proof case final p? when p.hasCredentials) {
        final draft = (reply.raw as Map).cast<String, Object?>(), hints = task.hints();
        final fixed = await p.request([
          {
            'role': 'user',
            'content': '材料：\n${task.message}\n\n要校对的画像：\n${jsonEncode({for (final MapEntry(:key, :value) in draft.entries) if (!portraitDrafts.contains(key)) key: value})}'
                '${hints.isEmpty ? '' : '\n\n程序查出来的：\n${hints.map((h) => '- $h').join('\n')}'}',
          },
        ], beforeRequest: before);
        // 校对没成（服务出错、交回来的不合格）不算失败：用校对前那份（核对一遍，把它换回来）
        final raw = fixed.raw;
        if (raw is! Map || task.check({...draft, ...raw.cast<String, Object?>()}).isNotEmpty) task.check(draft);
      }
      return await s.tx(() async {
        if (!await valid()) return JobRunResult.lost;
        if (await task.publish(m.model) case final why?) {
          await queue.settle(job, 'cancelled', error: why);
          if (why == 'content_changed') await queue.enqueue(personId, idempotencyKey: '$personPortraitKind:$personId', stage: job['stage'] as String);
          return JobRunResult.superseded;
        }
        await queue.settle(job, 'done');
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

  Future<_Task> _person(String personId, bool force) async {
    if (!await portraitEligible(s, personId)) return _Task.over('not_eligible');
    final input = await readPortraitInput(s, personId, await readNetwork(s, today: portraitToday(s, tzName)));
    if (input == null) return _Task.over('no_cards');
    if (!force && !portraitDue((await s.q('SELECT * FROM person_portraits WHERE person_id=?', [personId])).firstOrNull, input, s.now)) return _Task.over('same');
    final revoked = await _struck(personId);
    Map<String, Object?>? portrait;
    var hints = const <String>[];
    return _Task(input.message, (raw) {
      final c = checkPortrait(raw, input, revoked: revoked);
      portrait = c.portrait;
      hints = c.dropped;
      return c.structural;
    }, () => hints, (model) async {
      if (!await portraitEligible(s, personId)) return 'not_eligible';
      await s.x(
        'INSERT INTO person_portraits (person_id, portrait_json, source_hash, card_ids_json, generated_utc_ms, model, prompt_version) VALUES (?,?,?,?,?,?,?) '
        'ON CONFLICT(person_id) DO UPDATE SET portrait_json=excluded.portrait_json, source_hash=excluded.source_hash, card_ids_json=excluded.card_ids_json, '
        'generated_utc_ms=excluded.generated_utc_ms, model=excluded.model, prompt_version=excluded.prompt_version',
        [personId, jsonEncode(portrait), input.hash, jsonEncode(input.cardIds.values.toList()), s.now, model, personPortraitPromptVersion],
      );
      return null;
    });
  }

  Future<_Task> _self(String selfId, bool force) async {
    final input = await readSelfInput(s, tzName: tzName);
    if (input == null || !input.enough) return _Task.over('not_enough');
    if (!force && (await s.q('SELECT source_hash FROM self_portraits ORDER BY month DESC LIMIT 1')).firstOrNull?['source_hash'] == input.hash) return _Task.over('same');
    final struck = await _struck(selfId);
    SelfDraft? draft;
    var hints = const <String>[];
    return _Task(input.message, (raw) {
      final c = checkSelf(raw, input, struck: struck);
      draft = c.draft;
      hints = c.dropped;
      return c.structural;
    }, () => hints, (model) async {
      if (chaptersSignature(await readChapters(s)) != input.chapters) return 'content_changed';
      await writeChapters(s, draft!.chapters, input.open);
      await s.x(
        'INSERT INTO self_portraits (month, portrait_json, source_hash, generated_utc_ms, model, prompt_version) VALUES (?,?,?,?,?,?) '
        'ON CONFLICT(month) DO UPDATE SET portrait_json=excluded.portrait_json, source_hash=excluded.source_hash, generated_utc_ms=excluded.generated_utc_ms, '
        'model=excluded.model, prompt_version=excluded.prompt_version',
        [portraitToday(s, tzName).substring(0, 7), jsonEncode(draft!.portrait), input.hash, s.now, model, selfPortraitPromptVersion],
      );
      return null;
    });
  }

  Future<Set<String>> _struck(String personId) async =>
      {for (final r in await s.q('SELECT text FROM portrait_revocations WHERE person_id=?', [personId])) r['text'] as String};
}

/// 一次画像要做的事。[done] 非空 = 不用请求（'same' 没变化，别的是取消的原因）；[check] 返回要返修的错误，[hints] 是最近一次核对时丢掉的、可疑的（校对时一起给）；
/// [publish] 在发布的事务里写结果，返回非空 = 不发布（原因）。
class _Task {
  _Task(this.message, this.check, this.hints, this.publish) : done = null;
  _Task.over(String this.done) : message = '', check = ((_) => const []), hints = (() => const []), publish = ((_) async => null);
  final String? done;
  final String message;
  final List<String> Function(Object? raw) check;
  final List<String> Function() hints;
  final Future<String?> Function(String model) publish;
}
