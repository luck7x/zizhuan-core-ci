// 按认人来源重建卡级人物结果，以及人工层变了之后要重建哪些卡（docs/extraction-retire-plan.md §6、§7）。都在调用方的事务里执行。
import '../../../infra/src/db/store.dart';
import '../commands/people_cards.dart' show personPendingCards;
import 'card_people_source.dart';
import 'people.dart';

/// 被连带作废的共享人工层行（person_aliases、rejection_rules、user_relations），表名 + 行。
typedef RevokedRow = ({String table, Row row});

/// 重建一张卡的人物结果与待确认。卡片已删除、没有来源，或来源不是当前版本时不做（旧结果本来就不显示），返回 false。
Future<bool> rebuildCardPeople(Store s, String cardId) async {
  final card = (await s.q('SELECT * FROM cards WHERE id=?', [cardId])).firstOrNull;
  final source = card == null ? null : await currentCardPeople(s, card);
  if (source == null) return false;
  await rebuildPeople(s, cardId, source);
  return true;
}

/// 人工层变了要重建哪些卡（撤销、恢复共用）：本卡、纠正所在的卡，以及别名或"不是人"变动影响到的同写法的卡。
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
