import 'dart:async';
import 'dart:convert';

import '../../../../infra/src/ai/envelope.dart';
import '../ai/thread_decider.dart';
import '../commands/thread_calibration.dart';
import '../../../extraction/src/projection/rebuild.dart';
import '../../../../infra/src/db/store.dart';
import 'thread_recall.dart';
import 'thread_context.dart';
import 'thread_jobs.dart';
import '../../../../infra/src/jobs/job_queue.dart';
import '../../../../infra/src/jobs/request_quota.dart';
import '../../../../infra/src/ai/decision.dart';
import '../../../../infra/src/calibration/calibration.dart';

class _ContextChanged implements Exception {}

class _QuotaReached implements Exception {}

class ThreadResolver {
  ThreadResolver(
    this.s,
    this.decider, {
    this.renewEvery = const Duration(seconds: 20),
  }) : queue = KindJobQueue(s, kind: 'resolve_threads');
  final Store s;
  final ThreadDecider? decider;
  final Duration renewEvery;
  final KindJobQueue queue;

  Future<JobRunResult?> runNext() async {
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
    try {
      return await _run(job, () => lost);
    } finally {
      timer.cancel();
    }
  }

  Future<JobRunResult> _run(Row job, bool Function() timerLost) async {
    final context = await readThreadContext(s, job['subject_id'] as String);
    Future<bool> valid() async => !timerLost() && await queue.holds(job);
    Future<JobRunResult> stale() => s.tx(() async {
      if (!await valid()) return JobRunResult.lost;
      await queue.settle(job, 'cancelled');
      await enqueueThreadResolution(s, job['subject_id'] as String);
      return JobRunResult.superseded;
    });
    if (context == null) return stale();
    final rejected = await rejectedThreadLinks(s),
        manual = foldManualThreadLinks(
          await readManualThreadLinks(s, context.cardId),
        );
    final links = deterministicThreadLinks(context, manual, rejected);
    final decisions = <CalibrationDecision>[];
    bool blocked(Row l) =>
        rejected.contains('${l['thread_id']}|${l['event_key']}') ||
        manual[(l['event_key'], l['thread_id'])]?['state'] == 'rejected' ||
        manual.entries.any(
          (m) =>
              m.key.$1 == l['event_key'] &&
              m.key.$2 != l['thread_id'] &&
              m.value['state'] == 'linked',
        );
    // 人工拒绝期间不重复请求，也不抹掉同一上下文里已有的模型观察，保证撤销后可立即还原。
    final old = await s.q(
      'SELECT payload_json FROM thread_resolution_outputs WHERE card_id=? AND source_run_id=? AND context_hash=? ORDER BY created_utc_ms DESC,rowid DESC LIMIT 1',
      [context.cardId, context.runId, context.hash],
    );
    if (old.isNotEmpty) {
      for (final previous
          in ((jsonDecode(old.single['payload_json'] as String) as Map)['links']
                  as List)
              .cast<Map>()) {
        final p = previous.cast<String, Object?>(),
            at = links.indexWhere(
              (l) =>
                  l['event_key'] == p['event_key'] &&
                  l['thread_id'] == p['thread_id'],
            );
        if (at >= 0 && links[at]['via'] == 'manual' && p['via'] != 'manual') {
          links[at] = {...p};
        }
        if (at < 0 && blocked(p)) links.add({...p});
      }
    }
    String? wait;
    Future<void> beforeRequest() => s.tx(() async {
      if (!await valid()) throw _ContextChanged();
      final current = await readThreadContext(s, context.cardId);
      if (current == null ||
          current.hash != context.hash ||
          current.runId != context.runId) {
        throw _ContextChanged();
      }
      if (!await reserveClefRequest(s)) throw _QuotaReached();
    });
    try {
      final service = decider;
      final recalled = context.candidates.length > 15
          ? await recallThreadCandidates(s, context, manual, rejected)
          : null;
      if ((service == null ||
              (service is ClefThreadDecider && !service.hasCredentials)) &&
          context.candidates.isNotEmpty) {
        wait = 'credentials';
      } else if (service != null) {
        final choices = <ThreadChoiceQuestion>[];
        for (final e in context.events) {
          final key = e['event_key'] as String;
          if (links.any((l) => l['event_key'] == key && !blocked(l))) continue;
          final candidates = (recalled?[key] ?? context.candidates)
              .where(
                (t) =>
                    !rejected.contains('${t.id}|$key') &&
                    manual[(key, t.id)]?['state'] != 'rejected',
              )
              .toList();
          if (candidates.isNotEmpty) {
            choices.add((
              eventKey: key,
              text: e['text'] as String,
              candidates: candidates,
            ));
          }
        }
        if (choices.isNotEmpty) {
          final answers = await service.choose(
            choices,
            beforeRequest: beforeRequest,
          );
          for (final q in choices) {
            final a = answers[q.eventKey];
            if (a == null ||
                !a.probability.isFinite ||
                a.probability < 0 ||
                a.probability > 1 ||
                (a.threadId != null &&
                    !q.candidates.any((t) => t.id == a.threadId))) {
              throw const DecisionError(ProviderErrorKind.badResponse);
            }
            if (a.threadId != null && a.probability >= .60) {
              links.add({
                'event_key': q.eventKey,
                'thread_id': a.threadId,
                'state': a.probability >= .85 ? 'linked' : 'possible',
                'via': 'decision',
                'model_choice_p': a.probability,
              });
            }
            decisions.add((
              task: 'thread_link',
              eventKey: q.eventKey,
              threadId: a.threadId,
              choice: a.threadId == null || a.probability < .60
                  ? 'none'
                  : a.probability >= .85
                  ? 'linked'
                  : 'possible',
              probability: a.probability,
              confidence: null,
            ));
          }
        }
        final kinds = <ThreadKindQuestion>[];
        for (final l in links) {
          if (blocked(l)) continue;
          final e = context.events.singleWhere(
            (e) => e['event_key'] == l['event_key'],
          );
          final t = context.candidates
              .where((t) => t.id == l['thread_id'])
              .firstOrNull;
          if (t != null) {
            kinds.add((
              eventKey: e['event_key'] as String,
              threadId: t.id,
              text: e['text'] as String,
              threadTitle: t.title,
            ));
          }
        }
        if (kinds.isNotEmpty) {
          final answers = await service.classify(
            kinds,
            beforeRequest: beforeRequest,
          );
          // 只检查实际出题的对象；过滤掉的归档目标和被人工屏蔽的历史观察不要求答案。
          for (final q in kinds) {
            final a = answers[threadAnswerKey(q.eventKey, q.threadId)];
            if (a == null ||
                !const {
                  'progress',
                  'mention',
                  'status_change',
                  'unrelated',
                }.contains(a.kind) ||
                !a.confidence.isFinite ||
                a.confidence < 0 ||
                a.confidence > 1 ||
                !a.probability.isFinite ||
                a.probability < 0 ||
                a.probability > 1 ||
                (a.targetStatus != null &&
                    (!const {'paused', 'ended'}.contains(a.targetStatus) ||
                        a.statusProbability == null ||
                        !a.statusProbability!.isFinite ||
                        a.statusProbability! < 0 ||
                        a.statusProbability! > 1))) {
              throw const DecisionError(ProviderErrorKind.badResponse);
            }
            final l = links.singleWhere(
              (l) =>
                  l['event_key'] == q.eventKey && l['thread_id'] == q.threadId,
            );
            l.addAll({
              'kind_raw': a.kind,
              'kind_p': a.probability,
              'kind_confidence': a.confidence,
              'target_status': a.targetStatus,
              'status_probability': a.statusProbability,
            });
            // 仅抽模型自动归属下的分类；alias 与人工分类覆盖不进入自动样本。
            if (l['via'] == 'decision' &&
                manual[(q.eventKey, q.threadId)]?['kind'] == null) {
              decisions.add((
                task: 'thread_kind',
                eventKey: q.eventKey,
                threadId: q.threadId,
                choice: a.kind,
                probability: a.probability,
                confidence: a.confidence,
              ));
            }
          }
        }
      }
    } on _ContextChanged {
      return stale();
    } on _QuotaReached {
      wait = 'quota';
    } on DecisionError catch (e) {
      if (const {
        ProviderErrorKind.auth,
        ProviderErrorKind.paymentRequired,
        ProviderErrorKind.blockedUserAgent,
      }.contains(e.kind)) {
        wait = e.kind.name;
      } else {
        final result = await queue.fail(
          job,
          e.kind.name,
          permanent: e.kind == ProviderErrorKind.badRequest,
        );
        return JobRunResult.values.byName(result);
      }
    } catch (_) {
      return JobRunResult.values.byName(await queue.fail(job, 'network'));
    }
    try {
      return await s.tx(() async {
        if (!await valid()) return JobRunResult.lost;
        final current = await readThreadContext(s, context.cardId);
        if (current == null ||
            current.hash != context.hash ||
            current.runId != context.runId) {
          return stale();
        }
        await s.x(
          'INSERT INTO thread_resolution_outputs (id,card_id,source_run_id,context_hash,payload_json,created_utc_ms) VALUES (?,?,?,?,?,?)',
          [
            s.newId(),
            context.cardId,
            context.runId,
            context.hash,
            jsonEncode({
              'links': links,
              'waiting': wait,
              'version': threadResolutionVersion,
            }),
            s.now,
          ],
        );
        await writeRandomCalibrationAudits(
          s,
          cardId: context.cardId,
          sourceRunId: context.runId,
          configHash: calibrationConfigHash(threadResolutionVersion),
          decisions: decisions,
        );
        await rebuildProjection(s, context.cardId);
        await queue.settle(
          job,
          wait == null
              ? 'done'
              : wait == 'quota'
              ? 'retry_wait'
              : 'waiting_dependency',
          error: wait,
          next: wait == 'quota' ? nextClefDay(s) : null,
        );
        return wait == null ? JobRunResult.done : JobRunResult.waiting;
      });
    } catch (_) {
      return JobRunResult.values.byName(
        await queue.fail(job, 'publish_failed'),
      );
    }
  }
}
