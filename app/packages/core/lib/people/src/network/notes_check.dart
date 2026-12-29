// 每天读一遍的输出校验（docs/understand-once-plan.md ②）：一件件事 → 账本的行。结构不对要返修；单条能救就救（原话抄错了，换成卡片里最像的那一句），
// 救不了的丢掉并记下原因（存在 relation_days.dropped_json，只留在本机）。
// 代码能判定的不交给模型：人要是档案里的、这一天确实说到的；"我"统一写成"你"；正文里写到名字的人都算有关；只涉及一个人时"他 / 她"按性别写对；刷到的、梦、固定关系的分量封顶。
// 是什么事没写的、没给分量的、写着很重的话却没有一条事从那附近来的：列出来返修一次（[gaps]），返修过还这样就算了。
import '../domain/model_refs.dart';
import '../domain/pronouns.dart' show pronounPattern, stripPronounNotes;
import '../knowledge/archive.dart';
import 'ledger.dart' show heavyWeight, knownKinds, ledgerMe;
import 'notes_input.dart';

/// 记下的一条（notes 一行）。[a]、[b] 只有两个别人之间的才有。
class DayNote {
  const DayNote.pair({required this.cardId, required String this.a, required String this.b, required this.text, required this.how, required this.quote})
      : about = 'pair', kind = '', people = const [], weight = 2, detail = const {};
  const DayNote.event({required this.cardId, required this.kind, required this.text, required this.people, required this.quote, required this.weight, required this.detail})
      : about = 'event', a = null, b = null, how = '';
  final String cardId, about, kind, text, how, quote;
  final String? a, b;
  final List<String> people;
  final int weight;
  final Map<String, Object?> detail;
}

/// 一天最多记这么多条（提示词里说 25 条）。
const maxDayEvents = 40;
const eventKinds = {'happen', 'plan', 'view', 'habit', 'selfsay', 'said', 'relation'};

// 去掉空白和"他 / 她"的指代标注再比（原文带了标注，模型照抄时可能带也可能不带）
String _bare(String s) => stripPronounNotes(s).replaceAll(RegExp(r'\s'), '');
String _str(Object? x) => x is String ? x.trim() : '';

/// 不在引号里的"我"写成"你"（"自我"除外）。
String asYou(String t) => t.replaceAllMapped(RegExp(r'“[^”]*”|「[^」]*」|"[^"]*"|(?<!自)我'), (m) => m[0] == '我' ? '你' : m[0]!);

final _date = RegExp(r'^\d{4}(-\d{2}(-\d{2})?)?$'), _sentence = RegExp(r'[^。！？!?\n]+[。！？!?]*');

final _code = RegExp(r'(?<![A-Za-z0-9])P\d{1,3}(?![A-Za-z0-9])'); // 漏写成编号的人：换成名字

/// when 里写了几个时候（"今天；暑假；12月21号晚上"）。
List<String> whens(Object? when) => [for (final x in _str(when).split(RegExp('[；;]'))) if (x.trim() case final t when t.isNotEmpty) t];

/// 说得很重的话：附近一条事都没记，多半是漏了。
final _loud = RegExp('气得|越想越|睡不着|没睡着|一宿没睡|一夜没睡|一晚上没睡|哭了|骗我|骗了我|瞒着|没法再?信|很难再|再也不|放不下|害怕|感动|愧疚|过意不去|对不起');

({List<DayNote> notes, List<String> structural, List<String> gaps, List<String> dropped}) checkNotes(Object? raw, NotesInput input, PersonArchive archive) {
  if (raw is! Map || raw['events'] is! List) {
    return (notes: const [], structural: const ['顶层应是 {"events": [...]}'], gaps: const [], dropped: const []);
  }
  final byKey = {for (final c in input.cards) c.key: c}, byName = {for (final p in archive.people) for (final n in [p.name, ...p.aliases]) n: p.id};
  final dropped = <String>[], gaps = <String>[], events = <DayNote>[], pairs = <DayNote>[], seen = <String>{}, covered = <String, List<int>>{};
  bool today(String id) {
    final p = archive.byId[id]!;
    return input.cards.any((c) => c.people.containsKey(id) || [p.name, ...p.aliases].any((n) => n.isNotEmpty && c.text.contains(n)));
  }

  /// 参与的人："我"、这一天说到的档案里的人、称呼；对不上返回 null。
  String? person(Object? x) {
    final t = _str(x);
    if (t.isEmpty) return null;
    if (t == '我' || t == '你') return ledgerMe;
    final id = archive.byKey[refOf(t)]?.id ?? byName[t];
    if (id != null) return today(id) ? id : null;
    return refOf(t).startsWith(RegExp(r'P\d')) || t.length > 12 ? null : asYou(t);
  }

  for (final (i, e) in (raw['events'] as List).indexed) {
    if (e is! Map || events.length >= maxDayEvents) {
      dropped.add('第 ${i + 1} 条：${e is Map ? '太多了' : '不是对象'}');
      continue;
    }
    final kind = eventKinds.contains(e['kind']) ? e['kind'] as String : 'happen';
    List<String> refs(Object? l) => {for (final x in l is List ? l : const []) ?person(x)}.toList();
    final who = refs(e['who']), to = [for (final x in refs(e['to'])) if (!who.contains(x)) x], ids = {for (final x in [...who, ...to]) if (archive.byId.containsKey(x)) x};
    final gender = ids.length == 1 && [...who, ...to].every((x) => x == ledgerMe || ids.contains(x)) ? archive.byId[ids.single]!.gender : '';
    String text(Object? x) {
      final t = asYou(stripPronounNotes(_str(x)).replaceAllMapped(_code, (m) => archive.byKey[m[0]]?.name ?? ''));
      return gender == '男' || gender == '女' ? t.replaceAllMapped(pronounPattern, (m) => m[2] == null ? (gender == '男' ? '他' : '她') : m[0]!) : t;
    }

    final what = text(e['what']);
    if (what.isEmpty || kind == 'relation' && ids.length < 2) {
      dropped.add('第 ${i + 1} 条：${what.isEmpty ? '没写是什么事' : '固定关系只记两个别人之间的'} $what');
      if (what.isEmpty) gaps.add('第 ${i + 1} 条的 what 是空的${_str(e['quote']).isEmpty ? '' : '（原话「${_str(e['quote'])}」）'}，写清楚是什么事');
      continue;
    }
    // 原话：在哪张卡里；抄错了就换成那张卡里和这件事最像的一句
    var quote = _str(e['quote']), card = byKey[refOf(e['card'], prefix: 'c')];
    bool has(NotesCard c, String q) => q.isNotEmpty && _bare(c.text).contains(_bare(q));
    if (card == null || !has(card, quote)) {
      final hits = [for (final c in input.cards) if (has(c, quote)) c];
      if (hits.length == 1) {
        card = hits.single;
      } else {
        final near = _nearest(what, card == null ? input.cards : [card]);
        if (near == null) {
          dropped.add('第 ${i + 1} 条：原话对不上 $what');
          continue;
        }
        dropped.add('第 ${i + 1} 条：原话抄错了，换成最像的一句 $quote');
        (card, quote) = near;
      }
    }
    if (!seen.add('${card.id}|$what')) continue;
    if (e['weight'] is! int) gaps.add('「${what.length > 24 ? what.substring(0, 24) : what}」没有写 weight');
    final times = whens(e['when']);
    if (times.length >= 3 && e['weight'] is int && (e['weight'] as int) >= heavyWeight) {
      gaps.add('「${what.length > 24 ? what.substring(0, 24) : what}」里有几件不同时候的事（${times.join('；')}）：以前的事和今天的事分开记，每条一件，分量各给各的；本来就是一件事就不用拆');
    }
    final known = knownKinds.contains(e['known']) ? e['known'] as String : '亲历';
    final most = known == '刷到' || kind == 'relation' ? 2 : known == '做梦' ? 3 : 5, // 梦只是线索，重的是它牵出来的那件事
         weight = (e['weight'] is int ? e['weight'] as int : 2).clamp(1, most);
    final on = _str(e['on']), feel = <Map<String, Object?>>[];
    for (final f in e['feel'] is List ? e['feel'] as List : const []) {
      if (f is! Map || _str(f['word']).isEmpty || !has(card, _str(f['quote']))) continue; // 情绪没有原话撑着的不要
      feel.add({'word': _str(f['word']), 'said': f['said'] == true, 'quote': stripPronounNotes(_str(f['quote']))});
    }
    for (final q in [quote, for (final f in feel) f['quote'] as String]) {
      final at = _bare(card.text).indexOf(_bare(q));
      if (at >= 0) (covered[card.id] ??= []).add(at);
    }
    final plain = stripPronounNotes(quote);
    // 模型常漏写参与的人：正文里写到名字的都算有关；一个人都没写的，写到"你"就是你
    if (who.isEmpty && to.isEmpty && what.contains('你')) who.add(ledgerMe);
    final named = {...ids, for (final p in archive.people) if (!ids.contains(p.id) && [p.name, ...p.aliases].any((n) => n.length >= 2 && what.contains(n)) && today(p.id)) p.id};
    events.add(DayNote.event(cardId: card.id, kind: kind, text: what, people: named.toList(), quote: plain, weight: weight, detail: {
      'who': who, 'to': to, 'known': known,
      for (final k in const ['teller', 'when', 'think', 'did', 'now', 'guess', 'why'])
        if (k == 'teller' ? switch (person(e[k])) { null => '', final id => archive.byId[id]?.name ?? (id == ledgerMe ? '' : id) } : text(e[k]) case final t when t.isNotEmpty) k: t,
      if (_date.hasMatch(on) && (kind == 'plan' || on.compareTo(input.date) <= 0)) 'on': on,
      if (e['strength'] is int) 'strength': (e['strength'] as int).clamp(1, 5),
      if (feel.isNotEmpty) 'feel': feel,
    }));
    // 涉及两个别人的：他们之间也算一条。人多的只算"谁对谁"
    final all = ids.toList(), few = all.length <= 3;
    for (var x = 0; x < all.length; x++) {
      for (var y = x + 1; y < all.length; y++) {
        if (!few && who.contains(all[x]) == who.contains(all[y])) continue;
        pairs.add(DayNote.pair(cardId: card.id, a: all[x], b: all[y], text: what, how: kind == 'relation' ? 'said' : 'event', quote: plain));
      }
    }
  }
  if (events.isEmpty && input.cards.fold(0, (n, c) => n + c.text.length) >= 60) {
    return (notes: const [], structural: const ['events 是空的：这一天写了不少，至少把发生的事和打算记下来'], gaps: const [], dropped: dropped);
  }
  for (final c in input.cards) {
    final t = _bare(c.text), at = covered[c.id] ?? const <int>[];
    var last = -300;
    for (final m in _loud.allMatches(t)) {
      if (m.start - last < 200 || at.any((x) => (x - m.start).abs() < 200)) continue;
      last = m.start;
      gaps.add('[${c.key}]「${t.substring((m.start - 24).clamp(0, t.length), (m.end + 16).clamp(0, t.length))}」附近的事一条都没记，看看是不是漏了');
    }
  }
  return (notes: [...events, ...pairs], structural: const [], gaps: gaps, dropped: dropped);
}

/// 和 [what] 用字最像的一句（按两个字两个字地比）；太不像返回 null。
(NotesCard, String)? _nearest(String what, List<NotesCard> cards) {
  Set<String> grams(String t) => {for (var i = 0; i + 1 < t.length; i++) t.substring(i, i + 2)};
  final want = grams(_bare(what));
  (NotesCard, String)? best;
  var most = 2;
  for (final c in cards) {
    for (final m in _sentence.allMatches(c.text)) {
      final n = grams(_bare(m[0]!)).intersection(want).length;
      if (n > most) (most, best) = (n, (c, m[0]!.trim()));
    }
  }
  return best;
}
