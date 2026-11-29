// 想法任务的调度（docs/thoughts-plan.md §4 入队）：四个入口——自动（改动到期、内容与上次成功不同）、失败重试（队列退避）、
// 强制重跑（当天页"重新找想法"）、历史补处理（设置页"为过去 N 天找想法"）。每个日期同时最多一个活动任务（幂等键）。
// 改动时刻与上次成功的指纹在 thought_days；任务状态以 processing_jobs 为准，经通用队列读写。
import '../../../base/src/day_due.dart';
import '../../../cards/src/day_cards.dart';
import '../../../infra/src/db/store.dart';
import '../../../infra/src/jobs/job_queue.dart';

const dayThoughtsKind = 'day_thoughts';
const dayThoughtsDelayMs = 3600000; // 最后一次改动满 1 小时，或改动之后经过下面的检查点（与全天整理同一政策，各自独立判断）
const dayThoughtsCheckpointHours = [12, 17, 23];
const dayThoughtsDailyRequests = 60; // 每天最多实际请求数（主请求与返修都算；等额度不算失败）
const _active = {'queued', 'running', 'retry_wait', 'waiting_dependency'};

KindJobQueue dayThoughtsQueue(Store s) => KindJobQueue(s, kind: dayThoughtsKind);

String _key(String date) => '$dayThoughtsKind:$date';

/// 这一天已经没有卡片：不调用模型，作废等待中的任务、清掉改动标记（来源卡删除时候选已由卡片协作者失效）。
Future<void> closeEmptyThoughtDay(Store s, String date) async {
  final q = dayThoughtsQueue(s);
  for (final j in await q.jobsFor(date)) {
    await q.cancelWaiting(j['id'] as String, reason: 'no_cards');
  }
  await s.x('UPDATE thought_days SET dirty_utc_ms=NULL WHERE logical_date=?', [date]);
}

/// 排这一天的任务。在跑的任务不动（它发布时会发现内容变了，不发布；之后再排）；旧指纹的等待任务作废后按新内容重排；
/// 同一内容已失败到底（dead）的，自动入口不反复新建。[manual]：同内容在退避中就提前到现在。返回 true = 有任务在排着。
Future<bool> _enqueue(Store s, String date, String hash, {required bool manual}) async {
  final q = dayThoughtsQueue(s), jobs = await q.jobsFor(date);
  for (final j in jobs.where((j) => _active.contains(j['state']))) {
    if (j['state'] == 'running') return true;
    if (j['stage'] == hash) {
      if (manual) await q.retryNow(j['id'] as String);
      return true;
    }
    await q.cancelWaiting(j['id'] as String, reason: 'content_changed');
  }
  if (!manual && jobs.any((j) => j['state'] == 'dead' && j['stage'] == hash)) return false;
  await q.enqueue(date, idempotencyKey: _key(date), stage: hash);
  return true;
}

/// 自动入口：标过改动、到期、内容与上次成功不同的日期排任务；改了又改回去的直接清掉标记。返回新排的个数。
Future<int> enqueueDayThoughts(Store s) => s.tx(() async {
  var n = 0;
  for (final d in await s.q('SELECT logical_date, dirty_utc_ms, done_hash FROM thought_days WHERE dirty_utc_ms IS NOT NULL ORDER BY logical_date')) {
    final date = d['logical_date'] as String, cards = await dayCards(s, date);
    if (cards.isEmpty) {
      await closeEmptyThoughtDay(s, date);
      continue;
    }
    final hash = dayHashOf(cards);
    if (hash == d['done_hash']) {
      await s.x('UPDATE thought_days SET dirty_utc_ms=NULL WHERE logical_date=?', [date]);
      continue;
    }
    final checkpoints = wallCheckpoints(date, cards.last['input_tz'] as String, dayThoughtsCheckpointHours);
    if (!dueAfterChange(d['dirty_utc_ms'] as int, s.now, delayMs: dayThoughtsDelayMs, checkpointsMs: checkpoints)) continue;
    final had = (await dayThoughtsQueue(s).jobsFor(date)).where((j) => _active.contains(j['state']) && j['stage'] == hash).isNotEmpty;
    if (await _enqueue(s, date, hash, manual: false) && !had) n++;
  }
  return n;
});

/// 强制重跑（当天页"重新找想法"）：不看改动标记，也绕过"同一指纹已成功"。返回 false = 这一天没有卡片。
Future<bool> rerunDayThoughts(Store s, String date) => s.tx(() async {
  final cards = await dayCards(s, date);
  if (cards.isEmpty) {
    await closeEmptyThoughtDay(s, date);
    return false;
  }
  return _enqueue(s, date, dayHashOf(cards), manual: true);
});

/// 历史补处理：[dates] 里有卡片、还没按当前内容成功过的日期排任务（不依赖改动标记；受每日额度约束，跑不完的次日继续）。返回排上的个数。
Future<int> backfillDayThoughts(Store s, Iterable<String> dates) => s.tx(() async {
  var n = 0;
  for (final date in dates) {
    final cards = await dayCards(s, date);
    if (cards.isEmpty) continue;
    final hash = dayHashOf(cards);
    final done = await s.q('SELECT 1 FROM thought_days WHERE logical_date=? AND done_hash=?', [date, hash]);
    if (done.isNotEmpty) continue;
    if (await _enqueue(s, date, hash, manual: false)) n++;
  }
  return n;
});
