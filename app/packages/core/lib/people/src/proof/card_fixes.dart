// 校对记录的读写（docs/autobiography-plan.md §7.1 A4）：哪张卡的哪个位置，听成了什么、该写什么、为什么。表归 people。
// 位置是 card_revision 那一版正文的坐标；和卡片当前版本对不上的行不算（用户又改过正文）。
import '../../../base/src/text/text_mapping.dart';
import '../../../infra/src/db/store.dart';
import '../domain/identity.dart';

/// 一处校对。[state]：applied 已改 / asked 拿不准，等你点 / proposed 旧卡片里找到的，等你过目 / reverted 你改回去的。
/// 正文里这个位置现在写的是：applied → [written]，其余 → [heard]。
typedef CardFix = ({String id, String cardId, int start, int end, String heard, String written, String kind, String personId, String sure, String reason, String state});

/// 现在有效的校对记录（卡片当前版本、没在回收站）：接在 FROM 后面，f = card_fixes，c = cards。界面的流式查询也用它。
const currentFixesSql = 'card_fixes f JOIN cards c ON c.id = f.card_id AND c.revision = f.card_revision AND c.deleted_utc_ms IS NULL';

/// 这些卡当前版本上的校对记录，每张按位置排。
Future<Map<String, List<CardFix>>> readCardFixes(Store s, Iterable<String> cardIds) async {
  final ids = cardIds.toSet().toList(), out = <String, List<CardFix>>{};
  if (ids.isEmpty) return out;
  for (final r in await s.q('SELECT f.* FROM $currentFixesSql '
      'WHERE f.card_id IN (${List.filled(ids.length, '?').join(',')}) ORDER BY f.card_id, f.start_at', ids)) {
    (out[r['card_id'] as String] ??= []).add(cardFixOf(r));
  }
  return out;
}

CardFix cardFixOf(Row r) => (
      id: r['id'] as String, cardId: r['card_id'] as String, start: r['start_at'] as int, end: r['end_at'] as int,
      heard: r['heard'] as String, written: r['written'] as String, kind: r['kind'] as String, personId: r['person_id'] as String,
      sure: r['sure'] as String, reason: r['reason'] as String, state: r['state'] as String,
    );

Future<void> insertCardFix(Store s, {required String cardId, required int revision, required (int, int) at, required String heard, required String written,
        required String kind, required String personId, required String sure, required String reason, required String state}) =>
    s.x('INSERT INTO card_fixes (id, card_id, card_revision, start_at, end_at, heard, written, kind, person_id, sure, reason, state, created_utc_ms) '
        'VALUES (?,?,?,?,?,?,?,?,?,?,?,?,?)', [s.newId(), cardId, revision, at.$1, at.$2, heard, written, kind, personId, sure, reason, state, s.now]);

/// 你在这张卡里改回去过的名字写法（规范化后）：不再改、也不再问，改过正文、重新认人之后也一样。
Future<Set<String>> keptNames(Store s, String cardId) async => {
      for (final r in await s.q("SELECT heard FROM card_fixes WHERE card_id=? AND kind='name' AND state='reverted'", [cardId])) normalizePersonText(r['heard'] as String),
    };

/// 卡片换了版本，校对记录跟过去：[m] 为空 = 正文没变；否则按位置搬，那几个字整段没了的留在旧版本上（不再显示）。
Future<void> carryCardFixes(Store s, String cardId, int from, int to, {TextMapping? m}) async {
  for (final r in await s.q('SELECT id, start_at, end_at FROM card_fixes WHERE card_id=? AND card_revision=?', [cardId, from])) {
    final a = r['start_at'] as int, b = r['end_at'] as int, at = m == null ? (a, b) : m.mapRange(a, b);
    if (at != null) await s.x('UPDATE card_fixes SET card_revision=?, start_at=?, end_at=? WHERE id=?', [to, at.$1, at.$2, r['id']]);
  }
}

/// 用户改了正文：以你的字为准，标记都去掉，只留改回去过的。
Future<void> clearCardFixes(Store s, String cardId) => s.x("DELETE FROM card_fixes WHERE card_id=? AND state<>'reverted'", [cardId]);

/// 用户说清楚了 [heard] 这个写法是谁（新的人、TA 也叫这个、不是人名）：各张卡上还在问的都撤掉。
Future<void> dropAskedFixes(Store s, String heard) => s.x("DELETE FROM card_fixes WHERE kind='name' AND state='asked' AND heard=?", [heard]);

/// [personId] 被听成过 [heard]：多一次或少一次（改回去时）。只进认人的提示词。
Future<void> countHeard(Store s, String personId, String heard, {int by = 1}) async {
  await s.x('INSERT INTO heard_forms (person_id, heard, times, last_utc_ms) VALUES (?1, ?2, ?3, ?4) '
      'ON CONFLICT(person_id, heard) DO UPDATE SET times=times+?3, last_utc_ms=?4', [personId, heard, by, s.now]);
  await s.x('DELETE FROM heard_forms WHERE person_id=? AND heard=? AND times<=0', [personId, heard]);
}
