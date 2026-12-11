// 大事的读取（docs/milestones-plan.md §5）：列表与详情（卡片数、涉及几个人、最近 12 周每周挂了几张卡片）、大事的卡片、卡片上的大事名、
// 一组卡片相关的大事。一律过滤已删大事、已删卡片。日界线与时区由调用方按当前设置传入，不存缓存。
// 2026-12-11 时间块删掉后，统计从"花了多久"改成按卡片算（用户定：一程山水只做人与事）。
import '../../../infra/src/db/store.dart';
import '../domain/weeks.dart';

const bigEventWeeks = 12;

class BigEventSummary {
  const BigEventSummary({required this.id, required this.name, required this.note, required this.status, required this.startedDate,
      this.endedDate, required this.color, required this.revision, required this.migrated, required this.weeks, required this.cards,
      required this.people});
  final String id, name, note, status, startedDate;
  final String? endedDate;
  final int color, revision;
  final bool migrated; // 从事件线迁来
  final List<int> weeks; // 最近 12 个自然周每周挂了几张卡片（按卡片的记录时间），旧的在前、本周最后
  final int cards; // linked、卡片未删
  final int people; // 这些卡片里出现的人（合并过的算一个），去重
  int get weekCards => weeks.last;
}

/// 未删的大事：进行中在前（按排序），已结束在后（结束日新的在前）；[id] 给了就只读这一件。
Future<List<BigEventSummary>> readBigEvents(Store s, {required String today, required int boundaryMin, required String tz, String? id}) async {
  final rows = await s.q(
      'SELECT e.*, (SELECT count(*) FROM card_event_links l JOIN cards c ON c.id = l.card_id AND c.deleted_utc_ms IS NULL '
      "WHERE l.big_event_id = e.id AND l.state = 'linked') AS cards FROM big_events e WHERE e.deleted_utc_ms IS NULL"
      "${id == null ? '' : ' AND e.id = ?'} ORDER BY e.status = 'ended', CASE WHEN e.status = 'ended' THEN e.ended_date END DESC, e.sort_order, e.id",
      [?id]);
  if (rows.isEmpty) return const [];
  final marks = List.filled(rows.length, '?').join(','), ids = [for (final r in rows) r['id']];
  final times = <String, List<int>>{};
  for (final r in await s.q('SELECT l.big_event_id, c.input_utc_ms FROM card_event_links l JOIN cards c ON c.id = l.card_id AND c.deleted_utc_ms IS NULL '
      "WHERE l.state = 'linked' AND l.big_event_id IN ($marks)", ids)) {
    times.putIfAbsent(r['big_event_id'] as String, () => []).add(r['input_utc_ms'] as int);
  }
  final people = {
    for (final r in await s.q('SELECT l.big_event_id, count(DISTINCT coalesce(pe.merged_into, pe.id)) AS n FROM card_event_links l '
        'JOIN cards c ON c.id = l.card_id AND c.deleted_utc_ms IS NULL JOIN card_people p ON p.card_id = c.id JOIN people pe ON pe.id = p.person_id '
        "WHERE l.state = 'linked' AND l.big_event_id IN ($marks) GROUP BY l.big_event_id", ids))
      r['big_event_id'] as String: r['n'] as int,
  };
  final windows = weekWindows(today, weeks: bigEventWeeks, boundaryMin: boundaryMin, tz: tz);
  return [
    for (final r in rows)
      BigEventSummary(
        id: r['id'] as String, name: r['name'] as String, note: r['note'] as String, status: r['status'] as String,
        startedDate: r['started_date'] as String, endedDate: r['ended_date'] as String?, color: r['color_argb'] as int,
        revision: r['revision'] as int, migrated: r['legacy_thread_id'] != null, cards: r['cards'] as int, people: people[r['id']] ?? 0,
        weeks: [for (final w in windows) (times[r['id']] ?? const []).where((t) => t >= w.start && t < w.end).length],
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

/// 给挂大事任务用的进行中大事（未删），按排序。只给名称和说明（ai-roles §6.3）。
Future<List<({String id, String name, String note})>> activeBigEventsForAi(Store s) async => [
      for (final r in await s.q("SELECT id, name, note FROM big_events WHERE status='active' AND deleted_utc_ms IS NULL ORDER BY sort_order, id"))
        (id: r['id'] as String, name: r['name'] as String, note: r['note'] as String),
    ];
