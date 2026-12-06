// 旧想法回顾（ai-roles A8、§5）：不用 AI，按规则挑。当天第一次需要时选定，今天页卡片和系统通知用同一批，打开多少次都不换。
import 'dart:math';

import '../../../infra/src/db/store.dart';

const resurfacePerDay = 3, resurfaceQuietDays = 30, resurfaceMinAgeDays = 7;

/// 卡片上的一条：[batchId] 给命令用；[revision] 是想法的版本。
typedef ResurfaceItem = ({String batchId, String thoughtId, int revision, String body, String logicalDate, String resurface});

/// 当天的回顾（还没处理的，按槽位）。当天还没有批次就先选：
/// 优先"那年今日"；其余从候选里按权重随机（less 0.25）；排除已删、不再出现、30 天内出现过、写下不满 7 天的；不够就少给。
Future<List<ResurfaceItem>> todayResurface(Store s, String logicalDate, {Random? random}) async {
  await s.tx(() async {
    if ((await s.q('SELECT 1 FROM resurface_batches WHERE logical_date=? LIMIT 1', [logicalDate])).isNotEmpty) return;
    final pool = await s.q('''
SELECT t.id, t.logical_date, t.resurface FROM thoughts t
WHERE t.deleted_utc_ms IS NULL AND t.resurface != 'never' AND t.created_utc_ms <= ?
  AND NOT EXISTS (SELECT 1 FROM resurface_batches b WHERE b.thought_id = t.id AND b.logical_date > date(?, '-$resurfaceQuietDays days'))
ORDER BY t.id''', [s.now - resurfaceMinAgeDays * 86400000, logicalDate]);
    final rnd = random ?? Random();
    final sameDay = [for (final r in pool) if (_sameDay(r['logical_date'] as String, logicalDate)) r]..shuffle(rnd);
    final rest = [
      for (final r in pool)
        if (!sameDay.contains(r)) (r, pow(rnd.nextDouble(), 1 / (r['resurface'] == 'less' ? 0.25 : 1.0))), // 加权随机：键 u^(1/w) 取大的
    ]..sort((a, b) => b.$2.compareTo(a.$2));
    final picked = [...sameDay, for (final (r, _) in rest) r].take(resurfacePerDay);
    for (final (slot, r) in picked.indexed) {
      await s.x('INSERT INTO resurface_batches(id, logical_date, slot, thought_id, created_utc_ms) VALUES (?,?,?,?,?)',
          [s.newId(), logicalDate, slot, r['id'], s.now]);
    }
  });
  return [
    for (final r in await s.q('''
SELECT b.id AS batch_id, t.id, t.revision, t.body, t.logical_date, t.resurface FROM resurface_batches b JOIN thoughts t ON t.id = b.thought_id
WHERE b.logical_date = ? AND b.handled_utc_ms IS NULL AND t.deleted_utc_ms IS NULL ORDER BY b.slot''', [logicalDate]))
      (batchId: r['batch_id'] as String, thoughtId: r['id'] as String, revision: r['revision'] as int, body: r['body'] as String,
          logicalDate: r['logical_date'] as String, resurface: r['resurface'] as String),
  ];
}

/// 那年今日：月日相同、年份更早。
bool _sameDay(String date, String today) => date.substring(4) == today.substring(4) && date.compareTo(today) < 0;
