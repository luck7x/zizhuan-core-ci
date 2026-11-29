// 逐卡抽取输出 → 认人输入（docs/people-plan.md S1）。只做格式转换，不做认人的过滤与求值；第 5 步随逐卡识别删除。
import '../../../../base/src/text/spans.dart';
import '../../../../people/src/projection/person_input.dart';

/// [extract]：当前有效切段下的抽取输出（`effectiveSegmentation` 的 extract）。
/// 提及按段序、段内原顺序；旧格式（没有 spans）按称呼在段内依次找位置。事实引用依次取大事的当事人、关系的两端。
CardPersonInput cardPersonInputFromExtract(Map extract) {
  final segs = [for (final seg in (extract['segments'] as List).cast<Map>()) seg['text'] as String];
  final refs = [
    for (final p in (extract['people'] as List).cast<Map>()) PersonRef(p['ref'] as String, p['surface'] as String, p['descriptor'] as String),
  ];
  final surfaceOf = {for (final p in refs) p.ref: p.surface};
  final occurrences = <PersonOccurrence>[];
  final events = (extract['events'] as List).cast<Map>().toList()..sort((a, b) => (a['segment'] as int).compareTo(b['segment'] as int));
  for (final ev in events) {
    final segment = ev['segment'] as int;
    for (final m in (ev['mentions'] as List).cast<Map>()) {
      final ref = m['person'];
      if (ref is! String) continue; // 认人原来也是跳过引用不到人的提及
      final alias = surfaceOf[ref];
      final at = <(int, int)>[];
      if (m['spans'] is List) {
        for (final a in (m['spans'] as List).cast<List>()) {
          at.add((a[0] as int, a[1] as int));
        }
      } else if (alias != null && alias.isNotEmpty) {
        for (var n = 1;; n++) {
          final a = locateNth(segs[segment], alias, n);
          if (a == null) break;
          at.add(a);
        }
      }
      occurrences.add(PersonOccurrence.mention(ref, segment, m['role'] as String? ?? 'mentioned', at)); // 被过滤的提及才可能没有角色
    }
  }
  for (final m in (extract['milestones'] as List).cast<Map>()) {
    for (final ref in (m['persons'] as List).cast<String>()) {
      occurrences.add(PersonOccurrence.fact(ref, m['segment'] as int));
    }
  }
  for (final r in (extract['relations'] as List).cast<Map>()) {
    for (final ref in [r['a'] as String, r['b'] as String]) {
      occurrences.add(PersonOccurrence.fact(ref, r['segment'] as int));
    }
  }
  return CardPersonInput(segmentTexts: segs, refs: refs, occurrences: occurrences);
}
