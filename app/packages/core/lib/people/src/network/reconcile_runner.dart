// 按对核对的调度与执行者（docs/person-knowledge-plan.md §4，流程照关系抽取的执行者）。
// 调度：每次领取前扫一遍——证据集合或双方用户资料变了（输入指纹和结论里存的不同）的对排任务；没有证据了的对删掉结论；
// 关系抽取还有排着或在跑的任务时先不排（证据还会变）。执行：领取 → 读这一对的输入 → 请求（每次实际请求前核对租约）→ 校验 →
// 结构不对时返修一次 → 发布事务：重核租约与指纹，整行替换这一对的结论、任务完成。
import 'dart:async';
import 'dart:convert';

import '../../../infra/src/ai/envelope.dart';
import '../../../infra/src/db/store.dart';
import '../../../infra/src/jobs/job_queue.dart';
import '../../../infra/src/jobs/service_pause.dart';
import '../ai/person_network_assets.dart';
import '../ai/person_network_model.dart';
import 'reconcile_input.dart';
import 'relations_jobs.dart' show dayRelationsKind;

const relationReconcileKind = 'relation_reconcile';
const _active = {'queued', 'running', 'retry_wait', 'waiting_dependency'};

KindJobQueue relationReconcileQueue(Store s) => KindJobQueue(s, kind: relationReconcileKind);

Future<bool> _extracting(Store s) async =>
    (await s.q("SELECT 1 FROM processing_jobs WHERE kind=? AND state IN ('queued','running') LIMIT 1", [dayRelationsKind])).isNotEmpty;

/// 排核对任务，返回新排的个数（见文件头）。
Future<int> enqueueRelationReconcile(Store s) => s.tx(() async {
      if (await _extracting(s)) return 0;
      final inputs = await readReconcileInputs(s);
      final done = <String, String>{};
      for (final r in await s.q('SELECT pair_key, source_hash FROM relation_beliefs')) {
        final pair = r['pair_key'] as String;
        if (inputs.containsKey(pair)) {
          done[pair] = r['source_hash'] as String;
        } else {
          await s.x('DELETE FROM relation_beliefs WHERE pair_key=?', [pair]);
        }
      }
      final q = relationReconcileQueue(s);
      var n = 0;
      for (final MapEntry(key: pair, value: input) in inputs.entries) {
        if (done[pair] == input.hash) continue;
        final jobs = await q.jobsFor(pair);
        var queued = false;
        for (final j in jobs.where((j) => _active.contains(j['state']))) {
          if (j['state'] == 'running' || j['stage'] == input.hash) {
            queued = true;
            continue;
          }
          await q.cancelWaiting(j['id'] as String, reason: 'content_changed');
        }
        if (queued || jobs.any((j) => j['state'] == 'dead' && j['stage'] == input.hash)) continue;
        await q.enqueue(pair, idempotencyKey: '$relationReconcileKind:$pair', stage: input.hash);
        n++;
      }
      return n;
    });

/// 核对还有排着或在跑的任务（画像先等它们）。
Future<bool> reconcilePending(Store s) async =>
    (await s.q("SELECT 1 FROM processing_jobs WHERE kind=? AND state IN ('queued','running') LIMIT 1", [relationReconcileKind])).isNotEmpty;

class _Lost implements Exception {}

class RelationReconcileRunner {
  RelationReconcileRunner(this.s, this.model, {this.renewEvery = const Duration(seconds: 20)}) : queue = relationReconcileQueue(s);
  final Store s;
  final StructuredTaskModel? model;
  final KindJobQueue queue;
  final Duration renewEvery;

  Future<JobRunResult?> runNext() async {
    await enqueueRelationReconcile(s);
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
      final pair = job['subject_id'] as String, input = (await readReconcileInputs(s, only: pair))[pair];
      if (input == null) {
        return await s.tx(() async {
          if (!await valid()) return JobRunResult.lost;
          await s.x('DELETE FROM relation_beliefs WHERE pair_key=?', [pair]);
          await queue.settle(job, 'cancelled', error: 'no_evidence');
          return JobRunResult.superseded;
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

      final user = {'role': 'user', 'content': input.message};
      var reply = await m.request([user], beforeRequest: before);
      if (await failed(reply.error) case final r?) return r;
      var check = checkReconcile(reply.raw, input);
      if (check.structural.isNotEmpty) {
        if (job['repair_used'] == 1) return JobRunResult.values.byName(await queue.fail(job, ProviderErrorKind.schemaViolation.name));
        Future<void> beforeRepair() async {
          if (!await valid() || !await s.tx(() async => await valid() && await queue.markRepairUsed(job))) throw _Lost();
        }

        reply = await m.request([
          user,
          {'role': 'assistant', 'content': jsonEncode(reply.raw)},
          {'role': 'user', 'content': '上一次的输出没有通过校验，请修正后重新输出完整的 JSON。错误：\n${check.structural.map((e) => '- $e').join('\n')}'},
        ], beforeRequest: beforeRepair);
        if (await failed(reply.error) case final r?) return r;
        check = checkReconcile(reply.raw, input);
        if (check.structural.isNotEmpty) return JobRunResult.values.byName(await queue.fail(job, ProviderErrorKind.schemaViolation.name));
      }
      final r = check.result!;
      return await s.tx(() async {
        if (!await valid()) return JobRunResult.lost;
        if ((await readReconcileInputs(s, only: pair))[pair]?.hash != input.hash) {
          await queue.settle(job, 'cancelled', error: 'content_changed');
          return JobRunResult.superseded;
        }
        await s.x(
          'INSERT OR REPLACE INTO relation_beliefs (pair_key, a_person_id, b_person_id, label, category, basis, status, confidence, supported_json, '
          'rejected_json, user_conflict, summary, source_hash, generated_utc_ms, model, prompt_version) VALUES (?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?)',
          [pair, input.a, input.b, r.label, r.category, r.basis, r.status, r.confidence, jsonEncode(r.supported), jsonEncode(r.rejected), r.userConflict,
            r.summary, input.hash, s.now, m.model, relationReconcilePromptVersion],
        );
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
}
