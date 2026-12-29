// 自画像的输出校验（docs/autobiography-plan.md §7.3 B）："此刻的你"没有、一条合格的 trait 都没有 → 要返修；单条不合格的丢掉。
// 每条 trait 至少两条依据、来自不同的日子（一件事看不出一个人是什么样）；别人说过的话，说话的人不能是你自己，还要在那一条的原话里一字不差；人名要是认识的人。
// 分量重的（★）没写到：列出来返修一次（[wants]）。"只是你猜的"要有账上的猜测撑着。
// 依据换成快照（卡片 id、日期、原话）；正文里漏出来的编号去掉；划掉过的不再要。
// 一路走来：从接着写的起点开始，按开头的日子排好、首尾相接（结束的日子由下一段的开头定，不用模型写的），起点之前、最近一条之后的不要；写了别的日子的事，记下来让校对去改。
import 'dart:convert' show jsonEncode;

import '../portrait/portrait_check.dart' show heaviestFirst, muddles, realGuess, withoutKeys;
import 'chapters.dart';
import 'self_input.dart';
import 'self_read.dart';

typedef SelfDraft = ({Map<String, Object?> portrait, List<ChapterDraft> chapters});

const _lens = {'look', 'want', 'dodge', 'trigger', 'loop', 'guess', 'relief'};
final _date = RegExp(r'^\d{4}-\d{2}-\d{2}$');
String _bare(String s) => s.replaceAll(RegExp(r'[\s「」“”"，。！？,.!?]'), '');

/// 真是别人说你的：说话的人不是你自己，那件事里写着 TA 说、夸、骂……，抄的这句说到"我"或"你"。
bool _saidOfMe(String who, String quote, SelfLine line) =>
    !const {'我', '你', '自己', '你自己'}.contains(who) && quote.contains(RegExp('[我你]')) && RegExp('${RegExp.escape(who)}[^。！？]{0,16}(说|夸|骂|问|评|笑|怪|觉得|劝)').hasMatch('${line.text}\n${line.quote}');

({SelfDraft? draft, List<String> structural, List<String> wants, List<String> dropped}) checkSelf(Object? raw, SelfInput input, {Set<String> struck = const {}}) {
  if (raw is! Map) return (draft: null, structural: const ['顶层应是一个 JSON 对象'], wants: const [], dropped: const []);
  final keys = input.lines.keys.toSet(), dropped = <String>[];
  String text(Object? v) => v is String ? withoutKeys(v, keys) : '';
  List<String> ids(Object? v) => {for (final k in v is List ? v : const []) if (k is String && keys.contains(k.trim())) k.trim()}.toList();
  List<SelfBasis> basis(List<String> ks) => [for (final k in ks) if (input.lines[k] case final l?) (card: l.card, date: l.date, quote: l.quote)];
  List<Map> maps(Object? v) => [for (final x in v is List ? v : const []) if (x is Map) x];
  bool gone(String t) => t.isEmpty || struck.contains(t);

  final now = raw['now'], nowText = now is Map ? text(now['text']) : '';
  final traits = <SelfPart>[];
  for (final t in maps(raw['traits'])) {
    final ks = ids(t['ids']), body = text(t['text']), title = text(t['title']);
    if (gone(body) || title.isEmpty || !_lens.contains(t['lens'])) continue;
    if ({for (final k in ks) input.lines[k]!.date}.length < 2) {
      dropped.add('只有一天的依据：$title');
      continue;
    }
    traits.add(SelfPart(kind: t['lens'] as String, title: title, text: body, basis: basis(ks)));
  }
  final structural = [
    if (nowText.isEmpty) 'now.text 不能为空',
    if (traits.isEmpty && !maps(raw['traits']).any((t) => struck.contains(text(t['text'])))) 'traits 里没有一条带上至少两条、来自不同日子的合法依据（m 或 u 编号）',
  ];
  
  // 一直放在心上的事
  final heavy = <(SelfPart, List<int>)>[], muddled = <String>[];
  for (final h in maps(raw['heavy'])) {
    final ks = ids(h['ids']), body = text(h['text']), title = text(h['title']);
    if (gone(body) || title.isEmpty || ks.isEmpty || heavy.length >= 4) continue;
    muddled.addAll(muddles(title, body, [for (final k in ks) input.lines[k]!.date]));
    heavy.add((SelfPart(title: title, text: body, touches: text(h['touches']), guess: ks.any((k) => input.lines[k]!.guessed) ? realGuess(text(h['guess'])) : '', basis: basis(ks)), [for (final k in ks) input.lines[k]!.weight]));
  }
  final used = {for (final m in RegExp(r'"([mu]\d{1,4})"').allMatches(jsonEncode(raw))) m[1]!};
  dropped.addAll(muddled);
  final wants = [
    ...muddled,
    if ([for (final MapEntry(:key, :value) in input.lines.entries) if (value.heavy && !used.contains(key)) '$key（${value.text.length > 24 ? '${value.text.substring(0, 24)}…' : value.text}）'] case final l when l.isNotEmpty)
      '这几件 ★ 的事还没写到，写进 heavy，或者写进别处（ids 要列上）：${l.join('、')}',
  ];
  if (structural.isNotEmpty) return (draft: null, structural: structural, wants: wants, dropped: dropped);

  final people = <SelfPart>[], voices = <SelfPart>[], changes = <SelfChange>[];
  for (final w in maps(raw['with'])) {
    final name = text(w['person']), ks = ids(w['ids']), body = text(w['text']);
    if (input.names[name] == null || ks.isEmpty || gone(body)) {
      dropped.add('和$name在一起时：人不认识或没有依据');
    } else if (people.length < 6 && !people.any((p) => p.title == name)) {
      people.add(SelfPart(title: name, text: body, personId: input.names[name], basis: basis(ks)));
    }
  }
  for (final v in maps(raw['voices'])) {
    final k = ids([v['id']]).firstOrNull, quote = v['quote'] is String ? (v['quote'] as String).trim() : '', who = text(v['who']);
    if (k == null || who.isEmpty || gone(quote) || !_saidOfMe(who, quote, input.lines[k]!) || !_bare(input.lines[k]!.quote).contains(_bare(quote))) {
      dropped.add('别人说你：不是别人说的，或者原话对不上 $quote');
    } else if (voices.length < 5) {
      voices.add(SelfPart(title: who, text: quote, personId: input.names[who], basis: basis([k])));
    }
  }
  for (final c in maps(raw['change'])) {
    final ks = ids(c['ids']), before = text(c['from']), after = text(c['to']);
    if (before.isEmpty || gone(after) || ks.isEmpty || changes.length >= 2) continue;
    changes.add(SelfChange(before: before, now: after, turn: text(c['turn']), basis: basis(ks)));
  }
  final chapters = _chapters(maps(raw['chapters']), input, text, (v) => basis(ids(v)));
  for (final (i, c) in chapters.indexed) {
    // 这一段的起止由下一段的开头定：依据落在外面，说明把别的日子的事写进来了
    final to = i + 1 < chapters.length ? dayAfter(chapters[i + 1].from, -1) : input.last;
    final out = {for (final b in c.basis) if (b.date.compareTo(c.from) < 0 || b.date.compareTo(to) > 0) b.date}.toList()..sort();
    if (out.isEmpty) continue;
    dropped.add('一路走来「${c.title}」是 ${c.from} 到 $to，却写了 ${out.join('、')} 的事');
    c.basis.removeWhere((b) => out.contains(b.date)); // 那几天的事让校对去挪，依据不留在这一段
  }
  return (
    draft: (
      portrait: {
        'v': 2,
        'own': input.own,
        'now': SelfPart(text: nowText, basis: basis(ids((now as Map)['ids']))).toJson(),
        'heavy': [for (final h in heaviestFirst(heavy)) h.toJson()],
        'traits': [for (final t in traits) t.toJson()],
        'with': [for (final w in people) w.toJson()],
        'voices': [for (final v in voices) v.toJson()],
        'changes': [for (final c in changes) {'before': c.before, 'now': c.now, 'turn': c.turn, 'basis': basisJson(c.basis)}],
        'unsure': {for (final u in raw['unsure'] is List ? raw['unsure'] as List : const []) if (text(u) case final x when !gone(x)) x}.take(3).toList(),
      },
      chapters: chapters,
    ),
    structural: const [],
    wants: wants,
    dropped: dropped,
  );
}

List<ChapterDraft> _chapters(List<Map> raw, SelfInput input, String Function(Object?) text, List<SelfBasis> Function(Object?) basis) {
  final out = <ChapterDraft>[];
  for (final c in [...raw]..sort((x, y) => '${x['from']}'.compareTo('${y['from']}'))) {
    final title = text(c['title']), body = text(c['text']);
    var from = '${c['from']}'.trim();
    if (title.isEmpty || body.isEmpty || !_date.hasMatch(from) || from.compareTo(input.last) > 0) continue;
    if ('${c['to']}'.compareTo(input.start) < 0) continue; // 整段都在定稿的里面：模型又写了一遍旧的
    if (out.isEmpty) from = input.start; // 第一段一定从接着写的起点开始，不留空档
    if (out.isNotEmpty && from.compareTo(out.last.from) <= 0) continue;
    out.add((title: title, from: from, text: body, basis: basis(c['ids']),
        people: {for (final p in c['people'] is List ? c['people'] as List : const []) ?input.names[text(p)]}.toList()));
  }
  return out;
}
