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
