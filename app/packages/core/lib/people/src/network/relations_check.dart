// 人际关系抽取的输出校验（2026-12-14）：结构不对（不是 {edges: [...]}）要返修；单条边不合格（编号不在这张卡、两端相同、
// 原文片段对不上、枚举不对）直接丢掉。同一张卡、同一对人、同一类只留一条。
import 'relations_input.dart';

class RelationLink {
  const RelationLink({required this.cardId, required this.a, required this.b, required this.type, required this.label, required this.polarity,
      required this.directed, required this.quote});
  final String cardId, a, b, type, label, polarity, quote; // a、b 是人物 id
  final bool directed;
}

const _types = {'stated_relation', 'interaction', 'referral'}, _polarities = {'positive', 'neutral', 'negative'};

String _bare(String s) => s.replaceAll(RegExp(r'\s'), '');

({List<RelationLink> links, List<String> structural, List<String> dropped}) checkRelations(Object? raw, RelationsInput input) {
  if (raw is! Map || raw['edges'] is! List) return (links: const [], structural: const ['顶层应是 {"edges": [...]}'], dropped: const []);
  final byKey = {for (final c in input.cards) c.key: c};
  final links = <RelationLink>[], dropped = <String>[], seen = <String>{};
  for (final e in raw['edges'] as List) {
    if (e is! Map) {
      dropped.add('边不是对象');
      continue;
    }
    final c = byKey[e['card']], a = e['a'], b = e['b'], quote = e['quote'], label = e['label'];
    if (c == null) {
      dropped.add('卡片编号不存在 ${e['card']}');
    } else if (a is! String || b is! String || a == b || !c.people.containsKey(a) || !c.people.containsKey(b)) {
      dropped.add('${e['card']} 的人物不在这张卡里 $a-$b');
    } else if (!_types.contains(e['type']) || !_polarities.contains(e['polarity']) || e['directed'] is! bool) {
      dropped.add('${e['card']} 的类型或倾向不对');
    } else if (label is! String || label.trim().isEmpty || label.trim().length > 12) {
      dropped.add('${e['card']} 的关系词不对');
    } else if (quote is! String || quote.trim().isEmpty || !_bare(c.text).contains(_bare(quote))) {
      dropped.add('${e['card']} 的原文片段对不上');
    } else {
      final pair = ([a, b]..sort()).join('|');
      if (!seen.add('${c.key}|$pair|${e['type']}')) continue;
      links.add(RelationLink(cardId: c.id, a: input.persons[a]!.id, b: input.persons[b]!.id, type: e['type'] as String, label: label.trim(),
          polarity: e['polarity'] as String, directed: e['directed'] as bool, quote: quote.trim()));
    }
  }
  return (links: links, structural: const [], dropped: dropped);
}
