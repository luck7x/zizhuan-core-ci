import 'dart:async';

import '../ai/person_decider.dart';
import '../../../infra/src/ai/envelope.dart';
import '../../../base/src/content_hash.dart';
import 'person_resolution_context.dart';
import '../../../infra/src/db/store.dart';
import '../../../infra/src/jobs/job_queue.dart';
import '../../../infra/src/jobs/request_quota.dart';
import '../../../infra/src/ai/decision.dart';

export 'person_resolution_context.dart' show readPersonResolutionHints;

/// 每个待确认 / 来源轮次 / 候选上下文一项；已完成/已失败同键也不重复请求。
Future<int> enqueuePeopleResolutions(Store s, {String? cardId}) =>
    s.tx(() async {
      final pending = await s.q(
        "SELECT dedupe_key FROM pending_confirmations WHERE kind IN ('new_person','person_choice') AND state='open' "
        '${cardId == null ? '' : 'AND card_id=?'} ORDER BY id',
        [?cardId],
      );
      var count = 0;
      for (final p in pending) {
        final key = (p['dedupe_key'] as String).substring(7),
            context = await readPersonResolutionContext(s, key);
        if (context == null ||
            await validPersonResolutionSuggestion(s, key) != null) {
          continue;
        }
        final idempotency =
            'people:${contentHash('$key|${context.runId}|${context.hash}')}';
        if ((await s.q(
          "SELECT 1 FROM processing_jobs WHERE kind='resolve_people' AND idempotency_key=?",
          [idempotency],
        )).isNotEmpty) {
          continue;
        }
        await s.x(
          "INSERT INTO processing_jobs(id,kind,subject_id,target_revision,generation,config_hash,idempotency_key,state,stage,created_utc_ms) "
          "VALUES (?,'resolve_people',?,?,?,?,?,'queued',?,?)",
          [
            s.newId(),
            context.card['id'],
            context.card['revision'],
            context.card['analysis_generation'],
            context.hash,
            idempotency,
            key,
            s.now,
          ],
        );
        count++;
      }
      return count;
    });

class _PersonResolutionLost implements Exception {}

class _PersonResolutionQuota implements Exception {}

class PersonResolver {
  PersonResolver(
    this.s,
    this.decider, {
    this.renewEvery = const Duration(seconds: 20),
  }) : queue = KindJobQueue(s, kind: 'resolve_people');
  final Store s;
  final PersonDecider? decider;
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
    Future<bool> holds() async => !lost && await queue.holds(job);
    Future<JobRunResult> settle(
      String state,
      JobRunResult result, {
      String? error,
      int? next,
    }) => s.tx(() async {
      if (!await holds()) return JobRunResult.lost;
      await queue.settle(job, state, error: error, next: next);
      return result;
    });
    try {
      final context = await readPersonResolutionContext(
        s,
        job['stage'] as String,
      );
      if (context == null ||
          context.hash != job['config_hash'] ||
          context.card['revision'] != job['target_revision']) {
        return await settle('cancelled', JobRunResult.superseded);
      }
      final source = await s.q('SELECT current_run_id FROM cards WHERE id=?', [
        job['subject_id'],
      ]);
      // 来源 run 还记录在幂等键中，来源换代就使旧任务失效。
      final expected =
          'people:${contentHash('${context.pendingKey}|${context.runId}|${context.hash}')}';
      if (source.isEmpty || job['idempotency_key'] != expected) {
        return await settle('cancelled', JobRunResult.superseded);
      }
      final service = decider;
      if (service == null ||
          (service is ClefPersonDecider && !service.hasCredentials)) {
        return await settle(
          'waiting_dependency',
          JobRunResult.waiting,
          error: 'credentials',
        );
      }
      Future<void> before() => s.tx(() async {
        if (!await holds()) throw _PersonResolutionLost();
        final current = await readPersonResolutionContext(
          s,
          context.pendingKey,
        );
        if (current == null ||
            current.hash != context.hash ||
            current.runId != context.runId) {
          throw _PersonResolutionLost();
        }
        if (!await reserveClefRequest(s)) throw _PersonResolutionQuota();
      });
      final answers = await service.choose([
        context.question,
      ], beforeRequest: before);
      final answer = answers[context.pendingKey];
      final codes = {
        'A',
        'G',
        'H',
        'I',
        for (var i = 0; i < context.question.candidates.length; i++)
          String.fromCharCode(66 + i),
      };
      if (answer == null ||
          !codes.contains(answer.choice) ||
          !answer.p.isFinite ||
          answer.p < 0 ||
          answer.p > 1 ||
          (answer.confidence != null &&
              (!answer.confidence!.isFinite ||
                  answer.confidence! < 0 ||
                  answer.confidence! > 1))) {
        throw const DecisionError(ProviderErrorKind.badResponse);
      }
      return await s.tx(() async {
        if (!await holds()) return JobRunResult.lost;
        final current = await readPersonResolutionContext(
          s,
          context.pendingKey,
        );
        if (current == null ||
            current.hash != context.hash ||
            current.runId != context.runId ||
            current.card['revision'] != context.card['revision']) {
          return settle('cancelled', JobRunResult.superseded);
        }
        final index = answer.choice.codeUnitAt(0) - 66;
        final person = index >= 0 && index < context.question.candidates.length
            ? context.question.candidates[index].id
            : null;
        final kind = person != null
            ? 'preselect'
            : const {'G', 'H'}.contains(answer.choice)
            ? 'fold'
            : null;
        // 折叠只影响可恢复的展示；0.85 阈值仅控制已有人物预选。
        if (kind != null &&
            (kind == 'fold' || answer.p >= personResolutionThreshold)) {
          await s.x(
            'INSERT OR IGNORE INTO person_resolution_suggestions(id,card_id,pending_key,source_run_id,context_hash,kind,person_id,choice,p,confidence,model,created_utc_ms) VALUES (?,?,?,?,?,?,?,?,?,?,?,?)',
            [
              s.newId(),
              context.card['id'],
              context.pendingKey,
              context.runId,
              context.hash,
              kind,
              person,
              answer.choice,
              answer.p,
              answer.confidence,
              '@cf/cloudflare/clef',
              s.now,
            ],
          );
        }
        await queue.settle(job, 'done');
        return JobRunResult.done;
      });
    } on _PersonResolutionLost {
      return await settle('cancelled', JobRunResult.superseded);
    } on _PersonResolutionQuota {
      return await settle(
        'retry_wait',
        JobRunResult.waiting,
        error: 'quota',
        next: nextClefDay(s),
      );
    } on DecisionError catch (e) {
      if (const {
        ProviderErrorKind.auth,
        ProviderErrorKind.paymentRequired,
        ProviderErrorKind.blockedUserAgent,
      }.contains(e.kind)) {
        return await settle(
          'waiting_dependency',
          JobRunResult.waiting,
          error: e.kind.name,
        );
      }
      return JobRunResult.values.byName(
        await queue.fail(
          job,
          e.kind.name,
          permanent: e.kind == ProviderErrorKind.badRequest,
        ),
      );
    } catch (_) {
      return JobRunResult.values.byName(await queue.fail(job, 'network'));
    } finally {
      timer.cancel();
    }
  }
}
