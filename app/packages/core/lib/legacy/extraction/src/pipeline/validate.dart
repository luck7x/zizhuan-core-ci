// S2 校验与定位（02 §5.2）：段、事件、人物提及与时间表达式。
import '../ai/validate_v3.dart';
import '../../../../people/src/domain/identity.dart';
import '../../../../base/src/text/spans.dart';

class Prepared {
  Prepared(this.payload, this.fatal, this.dropped);

  /// 清理后的结果：无效的单项已经去掉，投影可以直接用。[fatal] 非空时不可用。
  final Map payload;
  final List<String> fatal, dropped;
}

/// 整卡致命错误（schema 不符、段拼不回原文、切在字素簇中间、事件没有恰好覆盖各段、局部 ref 重复）进 [Prepared.fatal]；
/// 单项错误（无效人名/引用、时间表达式在段里找不到、指向不存在的大事）去掉并记入 [Prepared.dropped]。
/// extract 的 mentions 增加 spans：段内全部 UTF-16 [start,end)；同一规范化写法+说明只留一个提及，参与优先。
Prepared prepareExtraction(String text, Object? raw, Map schema) {
  final v = classifyV3(text, raw, schema);
  if (v.fatal.isNotEmpty) return Prepared(const {}, v.fatal, v.dropped);
  final o = raw as Map;
  final segs = [for (final s in o['segments'] as List) (s as Map)['text'] as String];
  if (locateSegments(text, segs) == null) return Prepared(const {}, ['segment boundary inside a grapheme cluster (cover)'], v.dropped);
  final dropped = [...v.dropped];
  final people = <String, Map>{};
  for (final p in (o['people'] as List).cast<Map>()) {
    final surface = p['surface'] as String;
    if (normalizePersonText(surface).isEmpty || isSelfOrPronoun(surface) || locateNth(text, surface, 1) == null) {
      dropped.add('person ignored: ${p['ref']} ($surface)');
      continue;
    }
    people[p['ref'] as String] = p;
  }
  bool validPerson(Object? ref, int segment) => people.containsKey(ref) && segs[segment].contains(people[ref]!['surface'] as String);
  final milestones = <Map>[], relations = <Map>[];
  for (final m in (o['milestones'] as List).cast<Map>()) {
    final segment = m['segment'] as int, persons = m['persons'] as List;
    if (segment < 0 || segment >= segs.length || persons.isEmpty || persons.any((p) => !validPerson(p, segment))) {
      dropped.add('milestone ignored: ${m['ref']}');
    } else {
      milestones.add(m);
    }
  }
  for (final r in (o['relations'] as List).cast<Map>()) {
    final segment = r['segment'] as int;
    if (segment < 0 || segment >= segs.length || r['a'] == r['b'] || !validPerson(r['a'], segment) || !validPerson(r['b'], segment)) {
      dropped.add('relation ignored: ${r['a']}-${r['b']}');
    } else {
      relations.add(r);
    }
  }
  final mrefs = {for (final m in milestones) m['ref']};

  List<Map> mentions(Map ev) {
    final seg = segs[ev['segment'] as int];
    final unique = <(String, String), Map>{};
    for (final m in (ev['mentions'] as List).cast<Map>()) {
      final p = people[m['person']];
      if (p == null) {
        dropped.add('mention ignored ref ${m['person']}');
        continue;
      }
      final surface = p['surface'] as String;
      final at = <(int, int)>[];
      for (var n = 1;; n++) {
        final span = locateNth(seg, surface, n);
        if (span == null) break;
        at.add(span);
      }
      if (at.isEmpty) {
        dropped.add('mention $surface not located in segment ${ev['segment']}');
        continue;
      }
      final key = (normalizePersonText(surface), normalizePersonText(p['descriptor'] as String));
      final prev = unique[key];
      if (prev == null) {
        unique[key] = {...m, 'spans': <List<int>>[for (final a in at) [a.$1, a.$2]]};
      } else {
        dropped.add('duplicate semantic mention ${m['person']} in segment ${ev['segment']}');
        if (m['role'] == 'participant') prev['role'] = 'participant';
        final all = <(int, int)>{
          for (final a in (prev['spans'] as List).cast<List<int>>()) (a[0], a[1]),
          ...at,
        }.toList()..sort((a, b) => a.$1.compareTo(b.$1));
        prev['spans'] = [for (final a in all) [a.$1, a.$2]];
      }
    }
    return unique.values.toList();
  }
  final events = [
    for (final ev in (o['events'] as List).cast<Map>())
      {
        ...ev,
        'mentions': mentions(ev),
        'time_mentions': [
          for (final t in (ev['time_mentions'] as List).cast<Map>())
            if (locateNth(segs[ev['segment'] as int], t['surface'] as String, t['occurrence'] as int) != null &&
                (t['target'] == 'event' || t['target'] == 'other' || mrefs.contains(t['target'])))
              t,
        ],
      },
  ];
  return Prepared({...o, 'people': people.values.toList(), 'events': events, 'milestones': milestones, 'relations': relations}, const [], dropped);
}

/// 降级结果（06 §8.2）：一卡一事件、无人物。
Map fallbackExtraction(String text) => {
      'segments': [{'text': text}],
      'people': [], 'milestones': [], 'relations': [],
      'events': [{'segment': 0, 'summary': '', 'tense': 'unknown', 'mentions': [], 'time_mentions': [], 'self_project_hint': 'none'}],
    };
