// 每天读一遍的输出校验（docs/autobiography-plan.md §7.2 N1）：结构不对（不是 {between: [...], me: [...]}）要返修；单条不合格直接丢掉——
// 两端不是档案里的人、有一端是"我"、两端相同、枚举不对、原文对不上。中转不执行 strict，card 漏了或写错时用原文在当天的卡里找，唯一对上才算。
// 两端都要有着落（代码能判定的就不交给模型）：卡片认出了 TA，或原文（含"他 / 她"的标注）里有 TA 的名字或别名，或认清了的"他俩"里有 TA。至少一端在这张卡里；
// 另一端可以在这一天别的卡里（"晚上他俩吵起来了"，是谁写在下午那张）。没有着落的丢掉。
// 原话里是"他俩""两个人"的，模型要先在 who 里说清指谁；两端都得在里面、或者在原话里点了名，不然多半是拿旁边的人凑的，丢掉。
import '../domain/model_refs.dart';
import '../domain/pronouns.dart' show stripPronounNotes;
import '../knowledge/archive.dart';
import 'notes_input.dart';

/// 记下的一条（notes 一行）。[a]、[b] 只有两个别人之间的才有；[about] 关于"我"的才用 [kind] 和 [people]。
/// [pointed]：这张卡里"他俩""两个人"各指谁（写来龙去脉时标在原文里，不让模型再猜一遍）。
class DayNote {
  const DayNote.pair({required this.cardId, required String this.a, required String this.b, required this.label, required this.text, required this.how,
      required this.tone, required this.quote, this.pointed = const []})
      : about = 'pair', kind = '', people = const [];
  const DayNote.me({required this.cardId, required this.kind, required this.text, required this.people, required this.quote})
      : about = 'me', a = null, b = null, label = '', how = '', tone = 'plain', pointed = const [];
  final String cardId, about, kind, label, text, how, tone, quote;
  final String? a, b;
  final List<String> people;
  final List<({String words, List<String> people})> pointed;

  /// 存进 with_json 的内容。
  Object get extra => about == 'me' ? people : [for (final p in pointed) {'words': p.words, 'people': p.people}];
}

/// "我"的记录一天最多这么多条（提示词里也这么说，多出来的不要）。
const maxMeNotes = 6;

const _how = {'said', 'event', 'sense'}, _tones = {'good', 'bad', 'plain'};
const meKinds = {'doing', 'feeling', 'care', 'want', 'decide', 'held', 'habit', 'selfsay', 'said', 'toward'};

// 去掉空白和"他 / 她"的指代标注再比（原文带了标注，模型照抄时可能带也可能不带）
String _bare(String s) => stripPronounNotes(s).replaceAll(RegExp(r'\s'), '');
String _str(Object? x) => x is String ? x.trim() : '';

({List<DayNote> notes, List<String> structural, List<String> dropped}) checkNotes(Object? raw, NotesInput input, PersonArchive archive) {
  if (raw is! Map || raw['between'] is! List || raw['me'] is! List) {
    return (notes: const [], structural: const ['顶层应是 {"between": [...], "me": [...]}'], dropped: const []);
  }
  final byKey = {for (final c in input.cards) c.key: c};
  final pairs = <DayNote>[], me = <DayNote>[], dropped = <String>[], seen = <String>{};
  String? person(Object? raw) => archive.byKey[refOf(raw)]?.id;
  bool present(String id, NotesCard c) {
    if (c.people.containsKey(id)) return true;
    final p = archive.byId[id]!;
    return [p.name, ...p.aliases].any((n) => n.isNotEmpty && c.text.contains(n));
  }

  bool today(String id) => input.cards.any((c) => present(id, c));

  // who：没点名的说法 → 指的那几个人（认清了的才算）
  final who = [
    for (final w in raw['who'] is List ? raw['who'] as List : const [])
      if (w is Map && w['people'] is List)
        (card: refOf(w['card'], prefix: 'c'), words: _bare(_str(w['words'])), people: {for (final p in w['people'] as List) ?person(p)}),
  ];
  Iterable<Set<String>> pointed(NotesCard c, String quote) =>
      [for (final w in who) if (w.card == c.key && w.words.isNotEmpty && w.people.isNotEmpty && _bare(quote).contains(w.words)) w.people];
  bool here(String id, NotesCard c, String quote) => present(id, c) || pointed(c, quote).any((p) => p.contains(id));
  bool meant(String id, NotesCard c, String quote) {
    final said = pointed(c, quote);
    final p = archive.byId[id]!;
    return said.isEmpty || said.any((s) => s.contains(id)) || [p.name, ...p.aliases].any((n) => n.isNotEmpty && quote.contains(n));
  }

  /// 这条说的是哪张卡：原话要在那张卡里一字不差；对不上返回 null。
  NotesCard? cardOf(Map<Object?, Object?> e, String quote) {
    final q = _bare(quote);
    if (q.isEmpty) return null;
    final c = byKey[refOf(e['card'], prefix: 'c')];
    if (c != null && _bare(c.text).contains(q)) return c;
    final hits = [for (final x in input.cards) if (_bare(x.text).contains(q)) x];
    return hits.length == 1 ? hits.single : null;
  }

  for (final e in raw['between'] as List) {
    if (e is! Map) {
      dropped.add('不是对象');
      continue;
    }
    final quote = _str(e['quote']), c = cardOf(e, quote), a = person(e['a']), b = person(e['b']), text = withoutRefs(_str(e['what']));
    if (c == null) {
      dropped.add('${e['card']} 的原文片段对不上');
    } else if (a == null || b == null || a == b) {
      dropped.add('${c.key} 的两端不对 ${e['a']}-${e['b']}');
    } else if (!(here(a, c, quote) && today(b) || here(b, c, quote) && today(a))) {
      dropped.add('${c.key} 的一端没有着落 ${e['a']}-${e['b']}');
    } else if (!meant(a, c, quote) || !meant(b, c, quote)) {
      dropped.add('${c.key} 的"他俩"不是这两个人 ${e['a']}-${e['b']}');
    } else if (text.isEmpty || !_how.contains(e['basis']) || !_tones.contains(e['tone'])) {
      dropped.add('${c.key} 的内容或枚举不对');
    } else if (seen.add('${c.id}|${pairKeyOf(a, b)}|$text')) {
      final label = withoutRefs(_str(e['relation']));
      pairs.add(DayNote.pair(cardId: c.id, a: a, b: b, label: label.length > 12 ? '' : label, text: text, how: e['basis'] as String,
          tone: e['tone'] as String, quote: stripPronounNotes(quote).trim(),
          pointed: [for (final w in who) if (w.card == c.key && w.words.isNotEmpty && w.people.isNotEmpty) (words: w.words, people: w.people.toList())]));
    }
  }
  for (final e in raw['me'] as List) {
    if (e is! Map || me.length >= maxMeNotes) {
      dropped.add('"我"的记录多出来的');
      continue;
    }
    final quote = _str(e['quote']), c = cardOf(e, quote), text = withoutRefs(_str(e['text']));
    if (c == null) {
      dropped.add('${e['card']} 的原文片段对不上');
    } else if (text.isEmpty || !meKinds.contains(e['kind'])) {
      dropped.add('${c.key} 的内容或类别不对');
    } else if (seen.add('${c.id}|me|$text')) {
      me.add(DayNote.me(cardId: c.id, kind: e['kind'] as String, text: text, quote: stripPronounNotes(quote).trim(),
          people: {for (final p in e['with'] is List ? e['with'] as List : const []) ?person(p)}.toList()));
    }
  }
  return (notes: [...pairs, ...me], structural: const [], dropped: dropped);
}
