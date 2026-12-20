import 'dart:async';
import 'dart:convert';

import '../../../infra/src/ai/envelope.dart';
import '../ai/person_info_planner.dart';
import 'person_info_context.dart';
import '../../../infra/src/db/store.dart';
import '../../../infra/src/jobs/job_queue.dart';
import '../../../infra/src/jobs/request_quota.dart';

/// 启动/确认人物/发布后调用；同人自上次成功运行新增三个事件提及才排队，同人已有活动任务则复用。
Future<int> enqueuePersonInfo(Store s, {String? personId}) => s.tx(() async {
  final people = await s.q(
    'SELECT id FROM people WHERE is_self=0 AND archived_utc_ms IS NULL AND merged_into IS NULL '
    '${personId == null ? '' : 'AND id=?'} ORDER BY id',
    [?personId],
  );
  var count = 0;
  for (final person in people) {
    final id = person['id'] as String,
        context = await readPersonInfoContext(s, id);
    if (context == null ||
        context.allEventKeys.difference(await personInfoSeen(s, id)).length <
            3) {
      continue;
    }
    if ((await s.q(
      "SELECT 1 FROM processing_jobs WHERE kind='person_info' AND subject_id=? AND stage=? AND state='dead'",
      [id, context.hash],
    )).isNotEmpty) {
      continue;
    }
    if ((await s.q(
      "SELECT 1 FROM processing_jobs WHERE kind='person_info' AND subject_id=? AND state IN ('queued','running','retry_wait','waiting_dependency')",
      [id],
    )).isNotEmpty) {
      continue;
    }
    await s.x(
      "INSERT INTO processing_jobs(id,kind,subject_id,idempotency_key,state,stage,created_utc_ms) VALUES (?,'person_info',?,?,'queued',?,?)",
      [s.newId(), id, 'person_info:$id', context.hash, s.now],
    );
    count++;
  }
  return count;
});

/// 一张卡的证据键从 [old] 换成 [now]（老卡的几段换成整卡一段）：谁看过其中任何一段，就算看过新的，不再当成新增。
Future<void> carryPersonInfoSeen(Store s, Set<String> old, String now) async {
  if (old.isEmpty || old.contains(now)) return;
  for (final r in await s.q("SELECT name, value_json FROM settings WHERE name GLOB 'person_info_seen:*'")) {
    final seen = (jsonDecode(r['value_json'] as String) as List).cast<String>();
    if (seen.any(old.contains) && !seen.contains(now)) {
      await s.x('UPDATE settings SET value_json=? WHERE name=?', [jsonEncode([...seen, now]), r['name']]);
    }
  }
}

/// 0.6.0 升级（docs/person-views-plan.md §2）：还没填性别或关系的人，人物资料建议从头再看一遍（提示词 v2 会建议这两项）。
Future<void> resetPersonInfoSeenWithoutDefaults(Store s) => s.x(
    "DELETE FROM settings WHERE name GLOB 'person_info_seen:*' AND substr(name, 18) IN (SELECT id FROM people p WHERE "
    "(SELECT COUNT(DISTINCT label) FROM person_fields f WHERE f.person_id = p.id AND f.label IN ('性别', '关系') AND f.value <> '' AND f.revoked_utc_ms IS NULL) < 2)");

class _PersonInfoLost implements Exception {}

/// 人物资料每天最多 20 次请求（自然日额度，实际 HTTP 请求前预占）。
Future<bool> reservePersonInfoRequest(Store s) =>
    reserveRequest(s, 'person_info', limit: 20);

class PersonInfoRunner {
  PersonInfoRunner(
    this.s,
    this.planner, {
    this.renewEvery = const Duration(seconds: 20),
  }) : queue = KindJobQueue(s, kind: 'person_info');
  final Store s;
  final PersonInfoPlanner? planner;
  final KindJobQueue queue;
  final Duration renewEvery;

  Future<JobRunResult?> runNext() async {
    // 也支持 App 刚保存密钥后直接驱动：等待任务由 resumeModelService 唤醒。
    await enqueuePersonInfo(s);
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
    Future<JobRunResult> settle(
      String state,
      JobRunResult result, {
      String? error,
      int? next,
    }) => s.tx(() async {
      if (!await valid()) return JobRunResult.lost;
      await queue.settle(job, state, error: error, next: next);
      return result;
    });
    try {
      final id = job['subject_id'] as String,
          context = await readPersonInfoContext(s, id);
      if (context == null) {
        return await settle('cancelled', JobRunResult.superseded);
      }
      if (context.allEventKeys.difference(await personInfoSeen(s, id)).length <
          3) {
        return await settle('done', JobRunResult.done);
      }
      final service = planner;
      await s.x(
        'UPDATE processing_jobs SET stage=? WHERE id=? AND lease_token=?',
        [context.hash, job['id'], job['lease_token']],
      );
      if (service == null || !service.hasCredentials) {
        return await settle(
          'waiting_dependency',
          JobRunResult.waiting,
          error: 'credentials',
        );
      }
      Future<void> before() => s.tx(() async {
        if (!await valid()) throw _PersonInfoLost();
        if (!await reservePersonInfoRequest(s)) throw PersonInfoQuota();
      });
      final result = await service.plan(context.input, beforeRequest: before);
      if (!await valid()) return JobRunResult.lost;
      if (result.quota) {
        return await settle(
          'retry_wait',
          JobRunResult.waiting,
          error: 'quota',
          next: nextClefDay(s),
        );
      }
      if (result.error != null) {
        final error = result.error!;
        if (const {
          ProviderErrorKind.auth,
          ProviderErrorKind.paymentRequired,
          ProviderErrorKind.blockedUserAgent,
        }.contains(error)) {
          return await settle(
            'waiting_dependency',
            JobRunResult.waiting,
            error: error.name,
          );
        }
        return JobRunResult.values.byName(
          await queue.fail(
            job,
            error.name,
            permanent: error == ProviderErrorKind.badRequest,
          ),
        );
      }
      return await s.tx(() async {
        if (!await valid()) return JobRunResult.lost;
        final current = await readPersonInfoContext(s, id);
        if (current == null || current.hash != context.hash) {
          await queue.settle(job, 'cancelled', error: 'context_changed');
          await enqueuePersonInfo(s, personId: id);
          return JobRunResult.superseded;
        }
        await publishPersonInfoSuggestions(s, context, result.suggestions);
        final seen = {
          ...await personInfoSeen(s, id),
          ...context.allEventKeys,
        }.toList()..sort();
        await s.x(
          'INSERT INTO settings(name,value_json) VALUES (?,?) ON CONFLICT(name) DO UPDATE SET value_json=excluded.value_json',
          ['person_info_seen:$id', jsonEncode(seen)],
        );
        await queue.settle(job, 'done');
        return JobRunResult.done;
      });
    } on _PersonInfoLost {
      return JobRunResult.lost;
    } on PersonInfoQuota {
      return await settle(
        'retry_wait',
        JobRunResult.waiting,
        error: 'quota',
        next: nextClefDay(s),
      );
    } catch (_) {
      return JobRunResult.values.byName(await queue.fail(job, 'network'));
    } finally {
      timer.cancel();
    }
  }
}
