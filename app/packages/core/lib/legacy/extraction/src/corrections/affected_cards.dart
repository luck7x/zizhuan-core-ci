import '../../../../infra/src/db/store.dart';
import '../projection/rebuild.dart';
import '../../../threads/src/projection/threads.dart';
import '../../../../people/src/commands/people_cards.dart';

/// reset 与 undo 共用：本卡、来源覆盖所在卡、同写法的 open/expired 待确认及当前观察。
class AffectedCards {
  final cards = <String>{};
  final aliasNorms = <String>{};
  final factSignatures = <(String, String)>{};
  final threadIds = <String>{};
  final _progressBefore = <String, Set<(String, int)>>{};

  /// undo 在改人工层之前调用；只有撤销真正恢复了有效进展，才按“恢复原卡”纠正 stale。
  Future<void> captureThreadProgress(Store s) async {
    for (final card in cards) { threadIds.addAll(await threadIdsForCard(s, card)); }
    for (final id in threadIds) {
      _progressBefore[id] = {for (final p in await readThreadProgress(s, id)) (p.eventKey, p.utcMs)};
    }
  }

  void collect(String table, Row row) {
    if ((table == 'user_overrides' || table == 'card_person_overrides') && row['card_id'] is String) cards.add(row['card_id'] as String);
    if (table == 'user_overrides' && row['thread_id'] is String) threadIds.add(row['thread_id'] as String);
    if (table == 'person_aliases') aliasNorms.add(row['alias_norm'] as String);
    if (table == 'rejection_rules' && row['kind'] == 'not_a_person') aliasNorms.add(row['rule_key'] as String);
    if (table == 'rejection_rules' && const {'milestone', 'relation'}.contains(row['kind'])) {
      factSignatures.add((row['kind'] as String, row['rule_key'] as String));
    }
  }

  Future<void> rebuild(Store s) async {
    for (final norm in aliasNorms) {
      cards.addAll(await personPendingCards(s, norm, includeExpired: true));
    }
    cards.addAll(await personObservedCards(s, aliasNorms));
    // 被拒绝后没有投影行，身份仍保留，撤销可据此找回所有曾被连带屏蔽的卡。
    for (final (kind, signature) in factSignatures) {
      cards.addAll((await s.q('SELECT DISTINCT card_id FROM fact_identities WHERE kind=? AND signature=?', [kind, signature]))
          .map((r) => r['card_id'] as String));
    }
    final sorted = cards.toList()..sort();
    for (final card in sorted) {
      threadIds.addAll(await threadIdsForCard(s, card));
      if ((await s.q('SELECT 1 FROM cards WHERE id=? AND deleted_utc_ms IS NULL', [card])).isNotEmpty) await rebuildProjection(s, card);
    }
    final restored = <String>{};
    for (final before in _progressBefore.entries) {
      if ((await readThreadProgress(s, before.key)).any((p) => !before.value.contains((p.eventKey, p.utcMs)))) restored.add(before.key);
    }
    await recomputeThreads(s, threadIds.difference(restored), correction: true);
    await recomputeThreads(s, restored, correction: true, restoringCard: true);
  }
}
