// schema v3 的业务不变量与整卡分类（docs/02 §5.2；逐条照 lab/model-contract/gemini_contract.py，错误文字一致以便对照）。
import '../../../../infra/src/ai/json_schema.dart';

int _nthFind(String hay, String needle, int n) {
  var pos = -1;
  for (var i = 0; i < (n < 1 ? 1 : n); i++) {
    pos = hay.indexOf(needle, pos + 1);
    if (pos < 0) return -1;
  }
  return pos;
}

List<String> checkV3(String text, Map o) {
  final errs = <String>[];
  final segs = [for (final s in o['segments'] as List) (s as Map)['text'] as String];
  final n = segs.length;
  if (segs.any((x) => x.isEmpty)) errs.add('empty segment (cover)');
  if (n > 12) errs.add('too many segments (cover)');
  if (segs.join() != text) errs.add('concat != text');
  final evSegs = [for (final e in o['events'] as List) (e as Map)['segment'] as int]..sort();
  if (evSegs.length != n || [for (var i = 0; i < n; i++) evSegs[i] == i].contains(false)) {
    errs.add('events do not cover segments 0..n-1 exactly once');
  }
  final people = (o['people'] as List).cast<Map>();
  final prefs = {for (final p in people) p['ref']: p};
  if (prefs.length != people.length) errs.add('duplicate person ref');
  final ms = (o['milestones'] as List).cast<Map>();
  final mrefs = {for (final m in ms) m['ref']};
  if (mrefs.length != ms.length) errs.add('duplicate milestone ref');
  for (final p in people) {
    final s = p['surface'] as String;
    if (!text.contains(s)) errs.add('person surface not in text: $s');
    if (const {'我', '自己', '他', '她', '他们', '她们'}.contains(s)) errs.add('self/pronoun listed as person: $s');
  }
  for (final ev in (o['events'] as List).cast<Map>()) {
    final si = ev['segment'] as int;
    if (si < 0 || si >= n) continue;
    final seg = segs[si];
    final seen = <Object?>{};
    for (final m in (ev['mentions'] as List).cast<Map>()) {
      final ref = m['person'];
      if (!prefs.containsKey(ref)) {
        errs.add('mention unknown ref $ref');
      } else if (!seg.contains(prefs[ref]!['surface'] as String)) {
        errs.add('mention ${prefs[ref]!['surface']} not in its segment');
      }
      if (seen.contains(ref)) errs.add('duplicate mention $ref in one event');
      seen.add(ref);
    }
    for (final t in (ev['time_mentions'] as List).cast<Map>()) {
      final surf = t['surface'] as String, occ = t['occurrence'] as int;
      if (occ < 1 || surf.isEmpty) {
        errs.add('time occurrence/surface invalid: $surf#$occ');
      } else if (_nthFind(seg, surf, occ) < 0) {
        errs.add('time $surf#$occ not found in segment');
      }
      final target = t['target'];
      if (target != 'event' && target != 'other' && !mrefs.contains(target)) errs.add('time target unknown: $target');
    }
  }
  for (final m in ms) {
    final persons = m['persons'] as List;
    if (persons.isEmpty || persons.any((p) => !prefs.containsKey(p))) errs.add('milestone persons invalid: ${m['ref']}');
    final s = m['segment'] as int;
    if (s < 0 || s >= n) errs.add('milestone segment invalid: ${m['ref']}');
  }
  for (final r in (o['relations'] as List).cast<Map>()) {
    if (!prefs.containsKey(r['a']) || !prefs.containsKey(r['b']) || r['a'] == r['b']) errs.add('relation refs invalid: ${r['a']}-${r['b']}');
    final s = r['segment'] as int;
    if (s < 0 || s >= n) errs.add('relation segment invalid');
  }
  return errs;
}

const _fatalMarkers = ['concat', 'cover', 'duplicate person ref', 'duplicate milestone ref'];

/// 整卡致命（schema 错误或切分/引用整体出错 → 修复重试一次，再失败退回一卡一事件）与单项丢弃。
({List<String> fatal, List<String> dropped}) classifyV3(String text, Object? o, Map schema) {
  final se = schemaErrors(o, schema);
  final be = se.isEmpty ? checkV3(text, o as Map) : <String>[];
  bool isFatal(String e) => _fatalMarkers.any(e.contains);
  return (fatal: [...se, ...be.where(isFatal)], dropped: be.where((e) => !isFatal(e)).toList());
}
