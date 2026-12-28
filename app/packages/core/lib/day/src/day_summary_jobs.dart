// 全天日程整理的调度（docs/m3-day-summary-plan §5）：待整理标记、内容指纹、到期判定、入队。
// 规则：只有卡片真的改了才整理；最后一次改动满 1 小时，或改动之后经过 12/17/23 点；没有改动绝不调用模型。
import 'dart:convert';

import '../../base/src/day_due.dart';
import '../../cards/src/day_cards.dart';
import '../../infra/src/db/store.dart';
import '../../infra/src/jobs/job_queue.dart';
import '../../people/src/pipeline/day_people_jobs.dart' show activeDayPeopleJob, startDayPeople;
import '../../people/src/pronouns/pronoun_jobs.dart' show pronounsRunning;

const dayDirtyPrefix = 'day_dirty:';
const dayCheckpointHours = [12, 17, 23];
const daySummaryDelayMs = 3600000;
const dayPeopleWaitMs = 2 * 3600000; // 等认人最多等这么久，之后照样整理并标注人物可能不全
const dayPeopleWaitError = 'day_people'; // 正在等认人的整理任务（retry_wait）记的原因

/// 卡片命令在自己的事务里调用，只在真实改动时调（新写、改正文、改输入时间的新旧两天、删除、恢复）。
Future<void> markDayDirty(Store s, String date) => s.x(
  'INSERT INTO settings(name,value_json) VALUES (?,?) ON CONFLICT(name) DO UPDATE SET value_json=excluded.value_json',
  ['$dayDirtyPrefix$date', jsonEncode(s.now)],
);

/// 这一天的三个固定时间点（按 [tzName] 的墙上时间）。
List<int> dayCheckpoints(String date, String tzName) => wallCheckpoints(date, tzName, dayCheckpointHours);

/// §5.2 的时间条件。
bool dayTimeDue(int lastChangedMs, int nowMs, List<int> checkpointsMs) =>
    dueAfterChange(lastChangedMs, nowMs, delayMs: daySummaryDelayMs, checkpointsMs: checkpointsMs);

/// 整理前要不要先等这一天认人、认清"他 / 她"（docs/extraction-retire-plan.md §3.4）：返回等到什么时候；null = 不等了，直接整理。
/// 没有认人任务就先排上，判断和排队在调用方的同一个事务里。"现在整理"也一样会等。
/// 起点按"日期 + 内容"记一次：重启、重排、反复点都不重新计时；内容变了才重新开始。
Future<int?> waitForDayPeople(Store s, String date, String hash) async {
  // 认人正在出错重试（服务不可用、模型用不了……）：不等它，先整理，人物可能不全（2026-12-12：原来会干等到 2 小时）
  final people = await activeDayPeopleJob(s, date);
  if (people != null && people['state'] == 'retry_wait' && !const {null, 'quota'}.contains(people['last_error_class'])) return null;
  if (!await startDayPeople(s, date) && !await pronounsRunning(s, date)) return null;
  await s.x(
    'INSERT INTO day_summary_waits (logical_date, source_hash, since_utc_ms) VALUES (?1, ?2, ?3) ON CONFLICT(logical_date) DO UPDATE '
    'SET source_hash=?2, since_utc_ms=CASE WHEN source_hash=?2 THEN since_utc_ms ELSE ?3 END',
    [date, hash, s.now],
  );
  final since = (await s.q('SELECT since_utc_ms FROM day_summary_waits WHERE logical_date=?', [date])).single['since_utc_ms'] as int;
  final until = since + dayPeopleWaitMs;
  return s.now < until ? until : null;
}

/// 这一天的一个认人任务、或"他 / 她"看完了（在它结算的同一个事务里，由装配注入）：有整理在等时，还有要认的就接着排下一批，
/// 没有了就让整理马上开始。没有整理在等就不管，按认人自己的到期规则走。
Future<void> dayPeopleSettled(Store s, String date) async {
  final waiting = await s.q(
      "SELECT id FROM processing_jobs WHERE kind='day_summary' AND subject_id=? AND state='retry_wait' AND last_error_class='$dayPeopleWaitError'", [date]);
  if (waiting.isEmpty || await startDayPeople(s, date) || await pronounsRunning(s, date)) return;
  for (final job in waiting) {
    await KindJobQueue(s, kind: 'day_summary').retryNow(job['id'] as String);
  }
}

/// 扫描待整理日期，到期的排一个 day_summary 任务；返回新排的个数。
/// [manual]：用户在当天页点"现在整理"/"重试"——跳过到期等待，并绕过同一指纹的 dead（§5.6）；要等认人时照样等（由执行者判断）。
/// [manual]：当天页"现在整理 / 重试"；再加 [force]："重新整理"（v1 升级、v2 有 warning），绕过"同指纹已整理过"（docs/day-layer-plan.md §4.7）。
Future<int> enqueueDaySummaries(Store s, {String? manual, bool force = false}) => s.tx(() async {
  final marks = await s.q(
    "SELECT name, value_json FROM settings WHERE substr(name, 1, ${dayDirtyPrefix.length})=? ${manual == null ? '' : 'AND name=?'}",
    [dayDirtyPrefix, if (manual != null) '$dayDirtyPrefix$manual'],
  );
  var n = 0;
  for (final m in marks) {
    final date = (m['name'] as String).substring(dayDirtyPrefix.length), last = jsonDecode(m['value_json'] as String) as int;
    final cards = await dayCards(s, date);
    if (cards.isEmpty) {
      await s.x('DELETE FROM day_summaries WHERE logical_date=?', [date]);
      await s.x('DELETE FROM settings WHERE name=?', [m['name']]);
      continue;
    }
    final hash = dayHashOf(cards);
    final stored = await s.q('SELECT source_hash FROM day_summaries WHERE logical_date=?', [date]);
    if (!force && stored.isNotEmpty && stored.single['source_hash'] == hash) {
      await s.x('DELETE FROM settings WHERE name=?', [m['name']]);
      continue;
    }
    final jobs = await s.q("SELECT state, stage FROM processing_jobs WHERE kind='day_summary' AND subject_id=?", [date]);
    if (manual != null && jobs.any((j) => j['state'] == 'retry_wait')) {
      // 退避中点"重试"：提前到现在，不另排
      await s.x("UPDATE processing_jobs SET next_attempt_utc_ms=? WHERE kind='day_summary' AND subject_id=? AND state='retry_wait'", [s.now, date]);
      n++;
      continue;
    }
    if (jobs.any((j) => const {'queued', 'running', 'retry_wait', 'waiting_dependency'}.contains(j['state']))) continue;
    if (manual == null) {
      if (jobs.any((j) => j['state'] == 'dead' && j['stage'] == hash)) continue;
      if (!dayTimeDue(last, s.now, dayCheckpoints(date, cards.last['input_tz'] as String))) continue;
    }
    await s.x(
      "INSERT INTO processing_jobs(id,kind,subject_id,idempotency_key,state,stage,created_utc_ms) VALUES (?,'day_summary',?,?,'queued',?,?)",
      [s.newId(), date, 'day_summary:$date', hash, s.now],
    );
    n++;
  }
  return n;
});

/// 当天页"重新整理"：没有待整理标记也排一次（标记设为现在，走正常额度与队列）；升级时不批量调用。
Future<int> forceDaySummary(Store s, String date) => s.tx(() async {
      await markDayDirty(s, date);
      return enqueueDaySummaries(s, manual: date, force: true);
    });
