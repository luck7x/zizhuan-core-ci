// 全天整理结果的校验与成形（docs/m3-day-summary-plan §4.3、§4.4、§6.2）。只用输入快照，不读库。
import 'ai/day_summary_v1_assets.dart';
import '../../infra/src/ai/json_schema.dart' show schemaErrors;
import '../../base/src/logical_day.dart';
import '../../base/src/time_rules.dart' show dayClockMinutes;
import 'day_summary_context.dart';

const _groups = ['timeline', 'backstory', 'plans', 'reflections'];

class DayCheck {
  const DayCheck(this.hard, this.time);
  final List<String> hard; // 结构、出处、人物：返修后仍有 → 这次失败
  final List<String> time; // 时间词不在本条出处里：返修后仍有 → 置空接受
  bool get ok => hard.isEmpty && time.isEmpty;
  List<String> get all => [...hard, ...time];
}

Iterable<(String, Map)> _items(Map m) sync* {
  for (final g in _groups) {
    for (final it in m[g] as List) {
      yield (g, it as Map);
    }
  }
  yield ('overview', m['overview'] as Map);
}

(int, int) _order(String clause) {
  final [c, i] = clause.substring(1).split('.');
  return (int.parse(c), int.parse(i));
}

/// 出处里连续的小句（同一张卡、编号相邻）拼成的原文段。
List<({String card, int start, String text})> _runs(Iterable<String> sources, Map<String, DayClause> by) {
  final xs = {for (final s in sources) if (by.containsKey(s)) s}.toList()
    ..sort((a, b) {
      final (x, y) = (_order(a), _order(b));
      return x.$1 != y.$1 ? x.$1 - y.$1 : x.$2 - y.$2;
    });
  final out = <({String card, int start, String text})>[];
  (int, int)? last;
  for (final s in xs) {
    final c = by[s]!, o = _order(s);
    if (last != null && last.$1 == o.$1 && last.$2 + 1 == o.$2) {
      final r = out.removeLast();
      out.add((card: r.card, start: r.start, text: r.text + c.text));
    } else {
      out.add((card: c.card, start: c.start, text: c.text));
    }
    last = o;
  }
  return out;
}

/// 时间词在出处连续原文里的位置（卡片、原文起止）；找不到 null。
({String card, int start, int end})? _locate(String word, Iterable<String> sources, Map<String, DayClause> by) {
  for (final r in _runs(sources, by)) {
    final i = r.text.indexOf(word);
    if (i >= 0) return (card: r.card, start: r.start + i, end: r.start + i + word.length);
  }
  return null;
}

DayCheck checkDaySummary(Object? o, DayInput input) {
  final se = schemaErrors(o, daySummaryV1Schema);
  if (se.isNotEmpty) return DayCheck(se.take(8).toList(), const []);
  final by = {for (final c in input.clauses) c.id: c}, ids = {for (final p in input.people) p.id};
  final hard = <String>[], time = <String>[];
  for (final (g, it) in _items(o as Map)) {
    final name = '$g「${it['title'] ?? it['text']}」', src = (it['sources'] as List).cast<String>();
    if (src.isEmpty && (g != 'overview' || (it['text'] as String).trim().isNotEmpty)) hard.add('$name没有出处');
    for (final x in src) {
      if (!by.containsKey(x)) hard.add('$name引用了不存在的小句 $x');
    }
    for (final p in (it['people'] as List?) ?? const []) {
      if (!ids.contains((p as Map)['person'])) hard.add('$name用了名单外的人 ${p['person']}');
    }
    for (final f in const ['time_text', 'time_end_text']) {
      final w = (it[f] as String?) ?? '';
      if (w.isNotEmpty && _locate(w, src, by) == null) time.add('$name的 $f"$w"不在这一条自己出处的连续原文里');
    }
  }
  return DayCheck(hard, time);
}

/// v2 的基础层（docs/day-layer-plan.md §5.2）：去掉 others 后就是 v1 的形状，照 v1 校验、返修与构建。
Map dayBaseOf(Map o) => {for (final e in o.entries) if (e.key != 'others') e.key: e.value};

typedef DayOthersCheck = ({bool ok, List<Map<String, Object?>> items, List<String> errors});

/// v2 的"他自己的事"单独校验：合法数组（含空数组）→ ok，规范化后的条目；任何一条不合格 → 整组本次不刷新（ok=false，保留上次的）。
DayOthersCheck checkDayOthers(Object? others, DayInput input) {
  if (others is! List) return (ok: false, items: const [], errors: const ['others 不是数组']);
  final by = {for (final c in input.clauses) c.id: c}, ids = {for (final p in input.people) p.id};
  final items = <Map<String, Object?>>[], errors = <String>[];
  for (final it in others) {
    if (it is! Map) {
      errors.add('others 里有一条不是对象');
      continue;
    }
    final title = it['title'], src = it['sources'], people = it['people'], tt = it['time_text'];
    final name = 'others「${title is String ? title : '?'}」', before = errors.length;
    if (title is! String || title.trim().isEmpty) errors.add('$name没有标题');
    if (src is! List || src.isEmpty || src.any((x) => x is! String || !by.containsKey(x))) errors.add('$name的出处不合格');
    if (people is! List || people.isEmpty || people.any((p) => p is! Map || !ids.contains(p['person']) || p['role'] != 'subject')) errors.add('$name的主角不合格');
    if (tt != null && tt is! String) errors.add('$name的 time_text 不是字符串');
    if (errors.length > before) continue;
    final sources = (src as List).cast<String>();
    items.add({
      'title': title, 'sources': sources,
      'people': [for (final p in people as List) {'person': (p as Map)['person'], 'role': 'subject'}],
      if (tt is String && tt.isNotEmpty && _locate(tt, sources, by) != null) 'time_text': tt, // 时间词不在出处里就不要
    });
  }
  return errors.isEmpty ? (ok: true, items: items, errors: const []) : (ok: false, items: const [], errors: errors);
}

/// 写进 day_summaries.items_json 的内容（§6.2）。时间词找不到出处的置空、标"未确定"；钟点由代码换算。
/// [others]：v2 的"他自己的事"校验结果；合格就写进 others，不合格只记 warning（发布时不刷新这一组）。
Map<String, Object?> buildDayItems(Map o, DayInput input, {required String model, String prompt = daySummaryV1PromptVersion, DayOthersCheck? others}) {
  final by = {for (final c in input.clauses) c.id: c}, card = {for (final c in input.cards) c.key: c};
  final warnings = <String>[if (input.recognizing > 0) '有 ${input.recognizing} 张卡片还没识别完，人物可能不全'];
  int cardMin(String key) => dayMinutesOf(input.date, card[key]!.inputUtcMs, card[key]!.tz);

  Map<String, Object?> scene(Map it) {
    final src = (it['sources'] as List).cast<String>(), title = it['title'] as String;
    var slot = it['slot'] as String, basis = it['slot_basis'] as String;
    final out = {'title': title, 'sources': src, 'people': it['people']};
    // 人工改过时间：锚点与出处小句重叠的那条更正优先（多于一条就只说"见卡片"）
    final fixes = [
      for (final f in input.fixes)
        if (src.any((x) => by[x] != null && by[x]!.card == f.card && by[x]!.start < f.end && f.start < by[x]!.end)) f,
    ];
    if (fixes.isNotEmpty) {
      final f = fixes.single0;
      return {...out, 'slot': slot, 'slot_basis': basis,
        'time': f == null || f.startMin == null ? {'see_card': true} : {'start': f.startMin, 'end': f.endMin, 'fixed': true}};
    }
    final time = <String, Object?>{};
    var dropped = false, approx = false;
    for (final (f, k) in const [('time_text', 'start'), ('time_end_text', 'end')]) {
      final w = it[f] as String;
      if (w.isEmpty) continue;
      final at = _locate(w, src, by);
      if (at == null) {
        dropped = true;
        warnings.add('「$title」的时间"$w"不在出处里，已去掉');
        continue;
      }
      time['${k}_text'] = w;
      final c = card[at.card]!;
      if (dotNumberInContext(w, c.text.substring(0, at.start), c.text.substring(at.end))) continue;
      final m = dayClockMinutes(w, slot: slot, cardMin: cardMin(at.card), boundaryMin: c.boundaryMin);
      if (m == null) continue;
      time[k] = m.min;
      approx = approx || m.approx;
    }
    if (time['start'] is int && time['end'] is int && (time['end'] as int) < (time['start'] as int)) {
      time.remove('end');
      warnings.add('「$title」结束早于开始，已去掉结束时间');
    }
    if (approx) time['approx'] = true;
    if (dropped && basis == 'stated' && !src.any((x) => by[x]?.text.contains(slot) ?? false)) (slot, basis) = ('无', 'none');
    if (basis == 'card_time' && src.isNotEmpty && by[src.first] != null) time['card_time'] = cardMin(by[src.first]!.card);
    return {...out, 'slot': slot, 'slot_basis': basis, 'time': time};
  }

  Map<String, Object?> note(Map it) => {'title': it['title'], 'sources': it['sources'], if (it['time_text'] case final String t when t.isNotEmpty) 'time_text': t};
  final m = o;
  return {
    'v': 1,
    'prompt': prompt,
    'model': model,
    'cards': {for (final c in input.cards) c.key: {'id': c.id, 'rev': c.revision}},
    'clauses': {for (final x in input.clauses) x.id: [x.card, x.start, x.end]},
    'people': {for (final p in input.people) p.id: {'name': p.name, 'refs': p.refs}},
    'overview': {'text': (m['overview'] as Map)['text'], 'sources': (m['overview'] as Map)['sources']},
    'timeline': [for (final it in m['timeline'] as List) scene(it as Map)],
    for (final g in const ['backstory', 'plans', 'reflections']) g: [for (final it in m[g] as List) note(it as Map)],
    if (others != null && others.ok) 'others': others.items,
    'warnings': [...warnings, if (others != null && !others.ok) '"他自己的事"没通过校验，这次没有更新：${others.errors.take(3).join('；')}'],
  };
}

extension<T> on List<T> {
  T? get single0 => length == 1 ? first : null;
}
