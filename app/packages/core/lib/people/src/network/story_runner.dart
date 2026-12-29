// 每一对写一次来龙去脉的调度与执行者（docs/autobiography-plan.md §7.2 N2，流程照每天读一遍的执行者）。
// 调度：每次领取前扫一遍——记录、双方资料、圈子或用户标的说法变了（输入指纹和存下的不同）的对排任务；没有记录了的对删掉那一段；
// 每天读一遍还有排着或在跑的任务时先不排（记录还会变）。执行：领取 → 读这一对的输入 → 请求（每次实际请求前核对租约）→ 校验，不对返修一次 →
// 发布事务：重核租约与指纹，整行替换、任务完成。
// 每一对都写完以后，同一个执行者再把全部人主动连一遍（people_web.dart，任务对象是 [webSubject]）。
import 'dart:async';
import 'dart:convert';

import '../../../infra/src/ai/envelope.dart';
import '../../../infra/src/db/store.dart';
import '../../../infra/src/jobs/job_queue.dart';
import '../../../infra/src/jobs/redo.dart';
import '../../../infra/src/jobs/service_pause.dart';
import '../ai/person_network_assets.dart';
import '../ai/person_network_model.dart';
import 'notes_jobs.dart' show dayNotesKind;
import 'people_web.dart';
import 'story_input.dart';

/// 任务种类沿用 0.7 以前的名字（见 [dayNotesKind]）。
const pairStoryKind = 'relation_reconcile';
const _active = {'queued', 'running', 'retry_wait', 'waiting_dependency'};

KindJobQueue pairStoryQueue(Store s) => KindJobQueue(s, kind: pairStoryKind);

Future<bool> _reading(Store s) async =>
    (await s.q("SELECT 1 FROM processing_jobs WHERE kind=? AND state IN ('queued','running') LIMIT 1", [dayNotesKind])).isNotEmpty;

/// 排任务，返回新排的个数（见文件头）。
Future<int> enqueuePairStories(Store s) => s.tx(() async {
      if (await _reading(s) || await redoReading(s)) return 0;
      final inputs = await readStoryInputs(s);
      final done = <String, String>{};
      for (final r in await s.q('SELECT pair_key, label, source_hash, prompt_version FROM pair_stories')) {
        final pair = r['pair_key'] as String, label = r['label'] as String;
        if (r['prompt_version'] == peopleWebPromptVersion && !inputs.containsKey(pair)) continue; // 主动连上的，日记里没有一起出现过
        if (inputs[pair] case final input?) {
          if (input.names.any(label.contains)) continue; // 以前的说法里写着名字：重写一次
          done[pair] = r['source_hash'] as String;
        } else {
          await s.x('DELETE FROM pair_stories WHERE pair_key=?', [pair]);
        }
      }
      final q = pairStoryQueue(s);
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
        await q.enqueue(pair, idempotencyKey: '$pairStoryKind:$pair', stage: input.hash);
        n++;
      }
      return n;
    });

/// 该把全部人再连一遍了就排上（日子没读完、来龙去脉没写完先不排）。
Future<bool> enqueueWeb(Store s) => s.tx(() async {
      if (await _reading(s) || await redoReading(s) || await storiesPending(s)) return false;
      final input = await readWebInput(s);
      if (input == null || !await webDue(s, input)) return false;
      final q = pairStoryQueue(s), jobs = await q.jobsFor(webSubject);
      if (jobs.any((j) => _active.contains(j['state']) || j['state'] == 'dead' && j['stage'] == input.hash)) return false;
      await q.enqueue(webSubject, idempotencyKey: '$pairStoryKind:$webSubject', stage: input.hash);
      return true;
    });

/// 还有排着或在跑的任务（画像先等它们）。
Future<bool> storiesPending(Store s) async =>
    (await s.q("SELECT 1 FROM processing_jobs WHERE kind=? AND state IN ('queued','running') LIMIT 1", [pairStoryKind])).isNotEmpty;

class _Lost implements Exception {}

class PairStoryRunner {
  PairStoryRunner(this.s, this.model, {this.web, this.renewEvery = const Duration(seconds: 20)}) : queue = pairStoryQueue(s);
  final Store s;
  final StructuredTaskModel? model, web; // web：把全部人连一遍用的；没给就不连
  final KindJobQueue queue;
  final Duration renewEvery;

  Future<JobRunResult?> runNext() async {
    if (await enqueuePairStories(s) == 0 && web != null) await enqueueWeb(s);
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
      final pair = job['subject_id'] as String, all = pair == webSubject ? await readWebInput(s) : null;
      final input = pair == webSubject ? null : (await readStoryInputs(s, only: pair))[pair];
      if (all == null && input == null) {
        return await s.tx(() async {
          if (!await valid()) return JobRunResult.lost;
          await s.x('DELETE FROM pair_stories WHERE pair_key=?', [pair]);
          await queue.settle(job, 'cancelled', error: 'no_evidence');
          return JobRunResult.superseded;
        });
      }
      if ((all?.hash ?? input!.hash) != job['stage']) return await settle('cancelled', JobRunResult.superseded, error: 'content_changed');
      final m = all == null ? model : web;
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

      final last = (await s.q('SELECT label FROM pair_stories WHERE pair_key=? AND prompt_version<>?', [pair, peopleWebPromptVersion])).firstOrNull?['label'] as String? ?? '';
      final user = {'role': 'user', 'content': all?.message ?? input!.message(last: last)};
      PairStory? story;
      List<WebLink>? links;
      // 该返修的；第二项 = 不返修也能用（漏连的）
      (List<String>, List<String>) check(Object? raw) {
        if (all != null) {
          final c = checkWeb(raw, all);
          links = c.links;
          return (c.structural, c.wants);
        }
        final c = checkStory(raw, input!);
        story = c.story;
        return (c.structural, const []);
      }

      var reply = await m.request([user], beforeRequest: before);
      if (await failed(reply.error) case final r?) return r;
      var (errors, wants) = check(reply.raw);
      if (errors.isNotEmpty || wants.isNotEmpty && job['repair_used'] != 1) {
        if (job['repair_used'] == 1) return JobRunResult.values.byName(await queue.fail(job, ProviderErrorKind.schemaViolation.name));
        reply = await m.request([
          user,
          {'role': 'assistant', 'content': jsonEncode(reply.raw)},
          {'role': 'user', 'content': '上一次的输出没有通过校验，请修正后重新输出完整的 JSON。错误：\n${[...errors, ...wants].map((e) => '- $e').join('\n')}'},
        ], beforeRequest: () async {
          if (!await valid() || !await s.tx(() async => await valid() && await queue.markRepairUsed(job))) throw _Lost();
        });
        if (await failed(reply.error) case final r?) return r;
        (errors, wants) = check(reply.raw);
      }
      if (errors.isNotEmpty) return JobRunResult.values.byName(await queue.fail(job, ProviderErrorKind.schemaViolation.name));
      return await s.tx(() async {
        if (!await valid()) return JobRunResult.lost;
        if ((all == null ? (await readStoryInputs(s, only: pair))[pair]?.hash : (await readWebInput(s))?.hash) != job['stage']) {
          await queue.settle(job, 'cancelled', error: 'content_changed');
          return JobRunResult.superseded;
        }
        if (all != null) {
          await writeWeb(s, all, links!, m.model);
          await queue.settle(job, 'done');
          return JobRunResult.done;
        }
        final r = story!;
        // 日记里看不出说法、但主动连上过：留着那个说法，只记下这次的指纹
        if (r.label.isEmpty && (await s.q("SELECT 1 FROM pair_stories WHERE pair_key=? AND prompt_version=?", [pair, peopleWebPromptVersion])).isNotEmpty) {
          await s.x('UPDATE pair_stories SET source_hash=? WHERE pair_key=?', [input!.hash, pair]);
          await queue.settle(job, 'done');
          return JobRunResult.done;
        }
        await s.x(
          'INSERT OR REPLACE INTO pair_stories (pair_key, a_person_id, b_person_id, label, how, now, tone, story, note_ids_json, source_hash, '
          'generated_utc_ms, model, prompt_version) VALUES (?,?,?,?,?,?,?,?,?,?,?,?,?)',
          [pair, input!.a, input.b, r.label, r.how, r.now, r.tone, r.story, jsonEncode(r.notes), input.hash, s.now, m.model, pairStoryPromptVersion],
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
