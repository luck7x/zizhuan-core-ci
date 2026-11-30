// 全天日程整理的调度（docs/m3-day-summary-plan §5）：待整理标记、内容指纹、到期判定、入队。
// 规则：只有卡片真的改了才整理；最后一次改动满 1 小时，或改动之后经过 12/17/23 点；没有改动绝不调用模型。
import 'dart:convert';

import '../../base/src/day_due.dart';
import '../../cards/src/day_cards.dart';
import '../../infra/src/db/store.dart';

const dayDirtyPrefix = 'day_dirty:';
const dayCheckpointHours = [12, 17, 23];
const daySummaryDelayMs = 3600000;
const dayRecognitionWaitMs = 2 * 3600000; // 等卡片识别最多等这么久，之后照样整理并标注人物可能不全
const _active = "('queued','running','retry_wait','waiting_dependency')";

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

/// 这一天还在等识别的卡片数（有活动中的识别任务）。
Future<int> dayCardsRecognizing(Store s, List<Row> cards) async {
  if (cards.isEmpty) return 0;
  final ids = [for (final c in cards) c['id']];
  return (await s.q(
    "SELECT COUNT(DISTINCT subject_id) AS n FROM processing_jobs WHERE kind='analyze_card' AND state IN $_active "
    'AND subject_id IN (${List.filled(ids.length, '?').join(',')})',
    ids,
  )).single['n'] as int;
}

/// 扫描待整理日期，到期的排一个 day_summary 任务；返回新排的个数。
/// [manual]：用户在当天页点"现在整理"/"重试"——跳过等待与识别等待，并绕过同一指纹的 dead（§5.6）。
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
      if (s.now - last < dayRecognitionWaitMs && await dayCardsRecognizing(s, cards) > 0) continue;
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
