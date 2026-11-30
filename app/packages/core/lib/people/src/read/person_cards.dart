// TA 出现过的卡片（docs/milestones-plan.md §5"和 TA 有关的大事"）：卡级人物结果已解析到 TA 或合并进 TA 的人，
// 只算卡片当前版本、未删的卡。只回答"哪些卡"，不管角色（一起 / 提到都算）。
import '../../../infra/src/db/store.dart';

Future<Set<String>> personCardIds(Store s, String personId) async {
  final merged = {for (final r in await s.q('SELECT id, merged_into FROM people')) r['id'] as String: r['merged_into'] as String?};
  bool into(String id) {
    String? at = id;
    for (var i = 0; at != null && i < 16; i++) {
      if (at == personId) return true;
      at = merged[at];
    }
    return false;
  }

  final ids = [for (final id in merged.keys) if (into(id)) id];
  if (ids.isEmpty) return {};
  return {
    for (final r in await s.q('SELECT DISTINCT m.card_id FROM card_people m JOIN cards c ON c.id = m.card_id AND c.deleted_utc_ms IS NULL '
        'AND m.card_revision = c.revision WHERE m.person_id IN (${List.filled(ids.length, '?').join(',')})', ids))
      r['card_id'] as String,
  };
}
