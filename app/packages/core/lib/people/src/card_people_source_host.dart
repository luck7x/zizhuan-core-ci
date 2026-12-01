// 人物宿主的新实现（docs/extraction-retire-plan.md §6、§7）：认人输入读来源表，重建只做人物。E2 起由装配使用，E1 只用于对拍。
import '../../infra/src/db/store.dart';
import 'card_people_host.dart';
import 'commands/people_cards.dart' show personPendingCards;
import 'projection/card_people_source.dart';
import 'projection/people.dart';

class SourceCardPeopleHost implements CardPeopleHost {
  const SourceCardPeopleHost();

  @override
  Future<CardPeopleSource> source(Store s, Row card) async =>
      await readCardPeopleSource(s, card['id'] as String, card['content'] as String) ?? (throw StateError('这张卡还没有认人来源'));

  @override
  Future<void> cardChanged(Store s, String cardId) => rebuildCardPeople(s, cardId);

  @override
  Future<void> sharedChanged(Store s, String cardId, List<RevokedRow> revoked) {
    final affected = AffectedPeopleCards()..cards.add(cardId);
    for (final r in revoked) {
      affected.collect(r.table, r.row);
    }
    return affected.rebuild(s);
  }
}

/// 按认人来源重建一张卡的人物结果与待确认。卡片已删除、没有来源或来源不是当前版本时不做（旧结果本来就不显示），返回 false。
Future<bool> rebuildCardPeople(Store s, String cardId) async {
  final rows = await s.q('SELECT c.*, st.source AS people_source FROM cards c JOIN card_people_state st ON st.card_id = c.id '
      'WHERE c.id=? AND c.deleted_utc_ms IS NULL AND st.card_revision = c.revision', [cardId]);
  if (rows.isEmpty) return false;
  final card = rows.single, source = await readCardPeopleSource(s, cardId, card['content'] as String);
  if (source == null) return false;
  await rebuildPeople(s, card, source.input, source.evidenceKeys, source.segments, wholeCard: card['people_source'] == 'day_people');
  return true;
}

/// 人工层变了要重建哪些卡（撤销、恢复与别名 / "不是人"变动共用）：本卡、纠正所在的卡、同写法的待确认与当前观察。
/// 放在 people：它最清楚别名和拒绝规则各影响哪些卡；撤销（更高层）直接用，people 不反向依赖撤销。
class AffectedPeopleCards {
  final cards = <String>{};
  final aliasNorms = <String>{};

  void collect(String table, Row row) {
    if (table == 'card_person_overrides' && row['card_id'] is String) cards.add(row['card_id'] as String);
    if (table == 'person_aliases') aliasNorms.add(row['alias_norm'] as String);
    if (table == 'rejection_rules' && row['kind'] == 'not_a_person') aliasNorms.add(row['rule_key'] as String);
  }

  Future<void> rebuild(Store s) async {
    for (final norm in aliasNorms) {
      cards.addAll(await personPendingCards(s, norm, includeExpired: true));
    }
    cards.addAll(await personSourceCards(s, aliasNorms));
    for (final card in cards.toList()..sort()) {
      await rebuildCardPeople(s, card);
    }
  }
}

/// 当前观察里声明过这些写法（规范化后）的卡，含没有形成人物结果的（被拒绝、已归到别的人）。
Future<Set<String>> personSourceCards(Store s, Set<String> aliasNorms) async => {
      if (aliasNorms.isNotEmpty)
        for (final r in await s.q(
            'SELECT DISTINCT r.card_id FROM card_person_refs r JOIN card_people_state st ON st.card_id = r.card_id '
            'JOIN cards c ON c.id = r.card_id AND c.revision = st.card_revision AND c.deleted_utc_ms IS NULL '
            'WHERE r.alias_norm IN (${List.filled(aliasNorms.length, '?').join(',')})',
            aliasNorms.toList()))
          r['card_id'] as String,
    };
