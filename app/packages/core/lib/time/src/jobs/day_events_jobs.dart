// 挂大事任务的调度（2026-12-11 从想法任务拆出，规则照旧）：卡片变了的日期，改动到期（最后一次改动满 1 小时，或之后经过 12 / 17 / 23 点）
// 且内容与上次成功不同才排任务；每个日期同时最多一个活动任务（幂等键）。改动时刻与上次成功的指纹在 event_days；任务状态以 processing_jobs 为准。
import '../../../base/src/day_due.dart';
import '../../../cards/src/day_cards.dart';
import '../../../infra/src/db/store.dart';
import '../../../infra/src/jobs/job_queue.dart';

const dayEventsKind = 'day_events';
const dayEventsDelayMs = 3600000;
const dayEventsCheckpointHours = [12, 17, 23];
const dayEventsDailyRequests = 60; // 每天最多实际请求数（主请求与返修都算；等额度不算失败）
const _active = {'queued', 'running', 'retry_wait', 'waiting_dependency'};

KindJobQueue dayEventsQueue(Store s) => KindJobQueue(s, kind: dayEventsKind);

/// 那一天有真实的卡片变化，到期后要重新挂。在调用方的事务里。
Future<void> markEventDayDirty(Store s, String date) => s.x(
      'INSERT INTO event_days (logical_date, dirty_utc_ms) VALUES (?, ?) ON CONFLICT(logical_date) DO UPDATE SET dirty_utc_ms=excluded.dirty_utc_ms',
      [date, s.now],
    );

/// 这一天已经没有卡片：不调用模型，作废等待中的任务、清掉改动标记。
Future<void> closeEmptyEventDay(Store s, String date) async {
  final q = dayEventsQueue(s);
  for (final j in await q.jobsFor(date)) {
    await q.cancelWaiting(j['id'] as String, reason: 'no_cards');
  }
  await s.x('UPDATE event_days SET dirty_utc_ms=NULL WHERE logical_date=?', [date]);
}

/// 自动入口：标过改动、到期、内容与上次成功不同的日期排任务；改了又改回去的直接清掉标记。在跑的任务不动（发布时发现内容变了不发布，之后再排）；
/// 旧指纹的等待任务作废后按新内容重排；同一内容已失败到底（dead）的不反复新建。返回新排的个数。
Future<int> enqueueDayEvents(Store s) => s.tx(() async {
      var n = 0;
      for (final d in await s.q('SELECT logical_date, dirty_utc_ms, done_hash FROM event_days WHERE dirty_utc_ms IS NOT NULL ORDER BY logical_date')) {
        final date = d['logical_date'] as String, cards = await dayCards(s, date);
        if (cards.isEmpty) {
          await closeEmptyEventDay(s, date);
          continue;
        }
        final hash = dayHashOf(cards);
        if (hash == d['done_hash']) {
          await s.x('UPDATE event_days SET dirty_utc_ms=NULL WHERE logical_date=?', [date]);
          continue;
        }
        final checkpoints = wallCheckpoints(date, cards.last['input_tz'] as String, dayEventsCheckpointHours);
        if (!dueAfterChange(d['dirty_utc_ms'] as int, s.now, delayMs: dayEventsDelayMs, checkpointsMs: checkpoints)) continue;
        final q = dayEventsQueue(s), jobs = await q.jobsFor(date);
        var queued = false;
        for (final j in jobs.where((j) => _active.contains(j['state']))) {
          if (j['state'] == 'running' || j['stage'] == hash) {
            queued = true;
            continue;
          }
          await q.cancelWaiting(j['id'] as String, reason: 'content_changed');
        }
        if (queued || jobs.any((j) => j['state'] == 'dead' && j['stage'] == hash)) continue;
        await q.enqueue(date, idempotencyKey: '$dayEventsKind:$date', stage: hash);
        n++;
      }
      return n;
    });
