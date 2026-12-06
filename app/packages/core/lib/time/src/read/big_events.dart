// 大事的读取（docs/milestones-plan.md §5）：列表与详情（时长、这周、12 周）、大事的卡片、卡片上的大事名、一组卡片相关的大事、标题记忆。
// 一律过滤已删大事；时间块照常属于它的大事，块被删才不计时长。日界线与时区由调用方按当前设置传入，不存缓存。
import '../../../infra/src/db/store.dart';
import '../domain/weeks.dart';

const bigEventWeeks = 12;

class BigEventSummary {
  const BigEventSummary({required this.id, required this.name, required this.note, required this.status, required this.startedDate,
      this.endedDate, required this.color, required this.revision, required this.migrated, required this.totalMs, required this.weeks,
      required this.cards});
  final String id, name, note, status, startedDate;
  final String? endedDate;
  final int color, revision;
  final bool migrated; // 从事件线迁来
  final int totalMs; // 全部历史累计
  final List<int> weeks; // 最近 12 个自然周的时长（毫秒），旧的在前、本周最后
  final int cards; // linked、卡片未删
  int get weekMs => weeks.last;
}

/// 未删的大事：进行中在前（按排序），已结束在后（结束日新的在前）；[id] 给了就只读这一件。
Future<List<BigEventSummary>> readBigEvents(Store s, {required String today, required int boundaryMin, required String tz, String? id}) async {
  final rows = await s.q(
      'SELECT e.*, (SELECT count(*) FROM card_event_links l JOIN cards c ON c.id = l.card_id AND c.deleted_utc_ms IS NULL '
      "WHERE l.big_event_id = e.id AND l.state = 'linked') AS cards FROM big_events e WHERE e.deleted_utc_ms IS NULL"
      "${id == null ? '' : ' AND e.id = ?'} ORDER BY e.status = 'ended', CASE WHEN e.status = 'ended' THEN e.ended_date END DESC, e.sort_order, e.id",
      [?id]);
  if (rows.isEmpty) return const [];
  final blocks = <String, List<({int start, int end})>>{};
  for (final b in await s.q('SELECT big_event_id, start_utc_ms, end_utc_ms FROM time_blocks WHERE deleted_utc_ms IS NULL AND big_event_id IN '
      '(${List.filled(rows.length, '?').join(',')})', [for (final r in rows) r['id']])) {
    blocks.putIfAbsent(b['big_event_id'] as String, () => []).add((start: b['start_utc_ms'] as int, end: b['end_utc_ms'] as int));
  }
  final windows = weekWindows(today, weeks: bigEventWeeks, boundaryMin: boundaryMin, tz: tz);
  return [
    for (final r in rows)
      BigEventSummary(
        id: r['id'] as String, name: r['name'] as String, note: r['note'] as String, status: r['status'] as String,
        startedDate: r['started_date'] as String, endedDate: r['ended_date'] as String?, color: r['color_argb'] as int,
        revision: r['revision'] as int, migrated: r['legacy_thread_id'] != null, cards: r['cards'] as int,
        totalMs: (blocks[r['id']] ?? const []).fold(0, (sum, b) => sum + b.end - b.start),
        weeks: weeklyMs(blocks[r['id']] ?? const [], windows),
      ),
  ];
}

/// 大事的卡片：linked、卡片未删，按记录时间新的在前。[revision] 是关联行的版本（移出时核对）。
Future<List<({String cardId, String content, int inputUtcMs, int revision})>> readBigEventCards(Store s, String id) async => [
      for (final r in await s.q('SELECT c.id, c.content, c.input_utc_ms, l.revision FROM card_event_links l JOIN cards c ON c.id = l.card_id '
          "JOIN big_events e ON e.id = l.big_event_id AND e.deleted_utc_ms IS NULL WHERE l.big_event_id = ? AND l.state = 'linked' "
          'AND c.deleted_utc_ms IS NULL ORDER BY c.input_utc_ms DESC, c.id', [id]))
        (cardId: r['id'] as String, content: r['content'] as String, inputUtcMs: r['input_utc_ms'] as int, revision: r['revision'] as int),
    ];

/// 卡片 → 它 linked 的未删大事（记录上的"# 大事名"），按大事排序。
Future<Map<String, List<({String id, String name})>>> bigEventsOfCards(Store s, Iterable<String> cardIds) async {
  final ids = cardIds.toSet().toList();
  if (ids.isEmpty) return {};
  final out = <String, List<({String id, String name})>>{};
  for (final r in await s.q('SELECT l.card_id, e.id, e.name FROM card_event_links l JOIN big_events e ON e.id = l.big_event_id AND e.deleted_utc_ms IS NULL '
      "WHERE l.state = 'linked' AND l.card_id IN (${List.filled(ids.length, '?').join(',')}) ORDER BY e.sort_order, e.id", ids)) {
    out.putIfAbsent(r['card_id'] as String, () => []).add((id: r['id'] as String, name: r['name'] as String));
  }
  return out;
}

/// 一组卡片相关的未删大事：与大事的 linked 卡片（未删）取交集，按不同卡去重计数，多的在前（人物页"和 TA 有关的大事"）。
Future<List<({String id, String name, int cards})>> bigEventsAmongCards(Store s, Set<String> cardIds) async {
  if (cardIds.isEmpty) return const [];
  final count = <String, Set<String>>{}, names = <String, String>{}, order = <String, int>{};
  for (final r in await s.q('SELECT l.card_id, e.id, e.name, e.sort_order FROM card_event_links l '
      'JOIN big_events e ON e.id = l.big_event_id AND e.deleted_utc_ms IS NULL JOIN cards c ON c.id = l.card_id AND c.deleted_utc_ms IS NULL '
      "WHERE l.state = 'linked'")) {
    if (!cardIds.contains(r['card_id'])) continue;
    final id = r['id'] as String;
    count.putIfAbsent(id, () => {}).add(r['card_id'] as String);
    names[id] = r['name'] as String;
    order[id] = r['sort_order'] as int;
  }
  final ids = count.keys.toList()..sort((a, b) => count[b]!.length != count[a]!.length ? count[b]!.length - count[a]!.length : order[a]! - order[b]!);
  return [for (final id in ids) (id: id, name: names[id]!, cards: count[id]!.length)];
}

/// 标题记忆（§4.2）：最近一次同标题、有关联、且大事仍进行中（未删）的块所属的大事；没有 → null。
Future<String?> rememberedBigEvent(Store s, String title) async {
  final t = title.trim();
  if (t.isEmpty) return null;
  final r = await s.q('SELECT b.big_event_id FROM time_blocks b JOIN big_events e ON e.id = b.big_event_id '
      "WHERE b.deleted_utc_ms IS NULL AND b.title = ? AND e.deleted_utc_ms IS NULL AND e.status = 'active' "
      'ORDER BY b.start_utc_ms DESC, b.id DESC LIMIT 1', [t]);
  return r.firstOrNull?['big_event_id'] as String?;
}

/// 搜索大事（§7.5）：名字或说明含查询文字（不分大小写），未删；进行中在前。条数少，直接查表、不进索引。
Future<List<({String id, String name, String status})>> searchBigEvents(Store s, String query) async {
  final q = query.trim().toLowerCase();
  if (q.isEmpty) return const [];
  return [
    for (final r in await s.q('SELECT id, name, status FROM big_events WHERE deleted_utc_ms IS NULL '
        "AND (instr(lower(name), ?) > 0 OR instr(lower(note), ?) > 0) ORDER BY status = 'ended', sort_order, id LIMIT 20", [q, q]))
      (id: r['id'] as String, name: r['name'] as String, status: r['status'] as String),
  ];
}

/// 给想法任务挂卡用的进行中大事（未删），按排序。只给名称和说明（ai-roles §6.3）。
Future<List<({String id, String name, String note})>> activeBigEventsForAi(Store s) async => [
      for (final r in await s.q("SELECT id, name, note FROM big_events WHERE status='active' AND deleted_utc_ms IS NULL ORDER BY sort_order, id"))
        (id: r['id'] as String, name: r['name'] as String, note: r['note'] as String),
    ];
