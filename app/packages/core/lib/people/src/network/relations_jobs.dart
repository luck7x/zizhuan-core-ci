// 按天抽人际关系的调度（2026-12-14）：卡片变了、或那一天认人结束时标改动；等那一天认人做完（关系要用认出来的人）、
// 内容指纹与上次成功不同才排任务，不另等时间（认人自己已有 1 小时 / 检查点的防抖）。每个日期同时最多一个活动任务。
// 每晚的画像批次前再全面核对一遍（catchUpRelationDays），漏标的、确认新人物后人变了的日期都会补上。
import '../../../infra/src/db/store.dart';
import '../../../infra/src/jobs/job_queue.dart';
import '../pipeline/day_people_jobs.dart' show activeDayPeopleJob, dayPeopleCards;
import '../pronouns/pronoun_jobs.dart' show pronounsPending;
import '../read/current_people.dart';
import 'relations_input.dart';

const dayRelationsKind = 'day_relations';
const _active = {'queued', 'running', 'retry_wait', 'waiting_dependency'};
const emptyRelationsHash = 'empty'; // 这一天没有认出已知的人的卡片

KindJobQueue dayRelationsQueue(Store s) => KindJobQueue(s, kind: dayRelationsKind);

/// 那一天的卡片或认出的人变了，要重新抽。在调用方的事务里。
Future<void> markRelationDayDirty(Store s, String date) => s.x(
      'INSERT INTO relation_days (logical_date, dirty_utc_ms) VALUES (?, ?) ON CONFLICT(logical_date) DO UPDATE SET dirty_utc_ms=excluded.dirty_utc_ms',
      [date, s.now],
    );

/// 这一天已经没有认出已知的人的卡片：删掉那一天 AI 抽的证据（用户划掉的留着），记成"空"。
Future<void> clearRelationDay(Store s, String date) async {
  final q = dayRelationsQueue(s);
  for (final j in await q.jobsFor(date)) {
    await q.cancelWaiting(j['id'] as String, reason: 'no_cards');
  }
  await s.x('DELETE FROM ai_relations WHERE logical_date=? AND revoked_utc_ms IS NULL', [date]);
  await s.x(
    'INSERT INTO relation_days (logical_date, dirty_utc_ms, done_hash, done_utc_ms) VALUES (?, NULL, ?, ?) '
    'ON CONFLICT(logical_date) DO UPDATE SET dirty_utc_ms=NULL, done_hash=excluded.done_hash, done_utc_ms=excluded.done_utc_ms',
    [date, emptyRelationsHash, s.now],
  );
}

/// 自动入口：标过改动、那一天认人已做完、内容与上次成功不同的日期排任务。返回新排的个数。
Future<int> enqueueDayRelations(Store s) => s.tx(() async {
      var n = 0;
      for (final d in await s.q('SELECT logical_date, done_hash FROM relation_days WHERE dirty_utc_ms IS NOT NULL ORDER BY logical_date')) {
        final date = d['logical_date'] as String;
        if (await activeDayPeopleJob(s, date) != null || (await dayPeopleCards(s, date)).isNotEmpty) continue; // 先等这一天认完人
        if (await pronounsPending(s, date)) continue; // 再等这一天的"他 / 她"看完（原文带上指代标注，docs/person-views-plan.md §3）
        final input = await readRelationsInput(s, date);
        if (input == null) {
          await clearRelationDay(s, date);
          continue;
        }
        if (input.hash == d['done_hash']) {
          await s.x('UPDATE relation_days SET dirty_utc_ms=NULL WHERE logical_date=?', [date]);
          continue;
        }
        final q = dayRelationsQueue(s), jobs = await q.jobsFor(date);
        var queued = false;
        for (final j in jobs.where((j) => _active.contains(j['state']))) {
          if (j['state'] == 'running' || j['stage'] == input.hash) {
            queued = true;
            continue;
          }
          await q.cancelWaiting(j['id'] as String, reason: 'content_changed');
        }
        if (queued || jobs.any((j) => j['state'] == 'dead' && j['stage'] == input.hash)) continue;
        await q.enqueue(date, idempotencyKey: '$dayRelationsKind:$date', stage: input.hash);
        n++;
      }
      return n;
    });

/// 全面核对：有认出已知的人的卡片、但指纹和上次成功不同的日期，以及以前抽过、现在已经没有这种卡片的日期，都标改动。返回标了几天。
/// 提示词版本进了指纹，升级后所有日期都会重抽。
Future<int> catchUpRelationDays(Store s) => s.tx(() async {
      final done = {for (final r in await s.q('SELECT logical_date, done_hash FROM relation_days')) r['logical_date'] as String: r['done_hash'] as String?};
      final dates = {
        for (final r in await s.q('SELECT DISTINCT c.record_date FROM $currentPeopleSql WHERE m.person_id IS NOT NULL'))
          r['record_date'] as String,
        for (final MapEntry(:key, :value) in done.entries) if (value != null && value != emptyRelationsHash) key,
      };
      var n = 0;
      for (final date in dates) {
        final input = await readRelationsInput(s, date);
        if ((input?.hash ?? emptyRelationsHash) == done[date]) continue;
        await markRelationDayDirty(s, date);
        n++;
      }
      return n;
    });
