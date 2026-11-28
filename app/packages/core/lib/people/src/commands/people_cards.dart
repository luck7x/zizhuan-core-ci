import '../domain/identity.dart';
import '../../../infra/src/db/store.dart';

/// 确认只找同写法的 open 人物待确认；撤销也找 expired，因为这些行曾被全局状态连带关闭。
Future<Set<String>> personPendingCards(Store s, String aliasNorm, {bool includeExpired = false}) async {
  final states = includeExpired ? "('open','expired')" : "('open')";
  return {
    for (final r in await s.q(
        "SELECT DISTINCT p.card_id FROM pending_confirmations p JOIN cards c ON c.id=p.card_id "
        "WHERE p.state IN $states AND p.kind IN ('new_person','person_choice') AND c.deleted_utc_ms IS NULL "
        "AND CASE WHEN json_valid(p.payload_json) THEN json_extract(p.payload_json, '\$.alias_norm') END = ? ORDER BY p.card_id", [aliasNorm]))
      r['card_id'] as String,
  };
}

/// 别名生效后新发布的卡可能从未产生待确认；拒绝规则生效后甚至没有提及。
/// 撤销仍须更新这些卡，因此同时从当前轮次的观察找同写法。SQL 只取写法，不在 Dart 解析整份 JSON。
Future<Set<String>> personObservedCards(Store s, Set<String> aliasNorms) async {
  final result = <String>{};
  if (aliasNorms.isEmpty) return result;
  final rows = await s.q(
      "SELECT c.id, CASE WHEN json_valid(p.value) THEN json_extract(p.value, '\$.surface') END AS surface "
      "FROM cards c JOIN run_outputs o ON o.run_id=c.current_run_id AND o.stage='extract' "
      "JOIN json_each(CASE WHEN json_valid(o.payload_json) THEN json_extract(o.payload_json, '\$.people') END) p "
      "WHERE c.deleted_utc_ms IS NULL ORDER BY c.id");
  for (final r in rows) {
    if (r['surface'] is String && aliasNorms.contains(normalizePersonText(r['surface'] as String))) result.add(r['id'] as String);
  }
  return result;
}
