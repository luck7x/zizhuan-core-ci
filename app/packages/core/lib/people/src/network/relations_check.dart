// 关系证据的输出校验（v2，docs/person-knowledge-plan.md §3）：结构不对（不是 {evidence: [...]}）要返修；单条不合格（两端不是档案里的人或 ME、
// 两端相同、原文对不上、枚举不对）直接丢掉。中转不执行 strict，card 漏了或写错时用原文在当天的卡里找，唯一对上才算。
// 除"我"之外的每一端都要在这张卡里有着落（2026-12-15，代码能判定的就不交给模型）：这张卡认出了 TA、原文里有 TA 的名字或别名、
// 或者指代判断里点了 TA 的名字；都没有的（把别处的人安到这张卡上）丢掉。
// 同一张卡、同一对人、同一类只留一条。
import '../domain/model_refs.dart';
import '../domain/pronouns.dart' show stripPronounNotes;
import '../knowledge/archive.dart';
import 'relations_input.dart';

/// 证据里"我"那一端的占位（发布时换成 is_self 的人物 id，没有就建）。
const meRef = 'ME';

class RelationLink {
  const RelationLink({required this.cardId, required this.a, required this.b, required this.type, required this.category, required this.label,
      required this.polarity, required this.directed, required this.quote, required this.resolve});
  final String cardId, a, b, type, category, label, polarity, quote, resolve; // a、b 是人物 id 或 [meRef]；type 用表里的写法（stated_relation……）
  final bool directed;
}

const _kinds = {'stated': 'stated_relation', 'interaction': 'interaction', 'referral': 'referral'};
const _polarities = {'positive', 'neutral', 'negative'};
const relationCategories = {'partner', 'family', 'friend', 'roommate', 'classmate', 'lab', 'colleague', 'superior', 'online', 'acquaintance', 'other'};

// 去掉空白和"他 / 她"的指代标注再比（原文带了标注，模型照抄时可能带也可能不带）
String _bare(String s) => stripPronounNotes(s).replaceAll(RegExp(r'\s'), '');

({List<RelationLink> links, List<String> structural, List<String> dropped}) checkRelations(Object? raw, RelationsInput input, PersonArchive archive) {
  if (raw is! Map || raw['evidence'] is! List) return (links: const [], structural: const ['顶层应是 {"evidence": [...]}'], dropped: const []);
  final byKey = {for (final c in input.cards) c.key: c};
  final links = <RelationLink>[], dropped = <String>[], seen = <String>{};
  String? person(Object? raw) {
    final ref = refOf(raw);
    return ref == meRef ? meRef : archive.byKey[ref]?.id;
  }

  bool present(String id, RelationsCard c, String resolve) {
    if (id == meRef || c.people.containsKey(id)) return true;
    final p = archive.byId[id]!;
    return [p.name, ...p.aliases].any((n) => n.isNotEmpty && (c.text.contains(n) || resolve.contains(n)));
  }

  for (final e in raw['evidence'] as List) {
    if (e is! Map) {
      dropped.add('证据不是对象');
      continue;
    }
    final quote = e['quote'] is String ? (e['quote'] as String).trim() : '', label = e['label'] is String ? (e['label'] as String).trim() : '';
    var c = byKey[e['card']];
    if (c == null && _bare(quote).isNotEmpty) {
      final hits = [for (final x in input.cards) if (_bare(x.text).contains(_bare(quote))) x];
      if (hits.length == 1) c = hits.single;
    }
    final a = person(e['a']), b = person(e['b']), type = _kinds[e['kind']], resolve = e['resolve'] is String ? (e['resolve'] as String).trim() : '';
    if (c == null) {
      dropped.add('卡片编号不存在 ${e['card']}');
    } else if (a == null || b == null || a == b) {
      dropped.add('${c.key} 的两端不对 ${e['a']}-${e['b']}');
    } else if (!present(a, c, resolve) || !present(b, c, resolve)) {
      dropped.add('${c.key} 的一端在这张卡里没有着落 ${e['a']}-${e['b']}');
    } else if (type == null || !_polarities.contains(e['polarity']) || e['directed'] is! bool) {
      dropped.add('${c.key} 的类型或倾向不对');
    } else if (label.isEmpty || label.length > 12) {
      dropped.add('${c.key} 的关系词不对');
    } else if (quote.isEmpty || !_bare(c.text).contains(_bare(quote))) {
      dropped.add('${c.key} 的原文片段对不上');
    } else {
      if (!seen.add('${c.key}|${pairKeyOf(a, b)}|$type')) continue;
      final category = type != 'stated_relation' ? 'none' : (relationCategories.contains(e['category']) ? e['category'] as String : 'other');
      links.add(RelationLink(cardId: c.id, a: a, b: b, type: type, category: category, label: label, polarity: e['polarity'] as String,
          directed: e['directed'] as bool, quote: stripPronounNotes(quote).trim(), resolve: resolve));
    }
  }
  return (links: links, structural: const [], dropped: dropped);
}
