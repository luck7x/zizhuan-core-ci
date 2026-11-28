/// 同一事件每对人只计一次；两两至少两次共现，按度数、ID 稳定贪心找最多三个团。
List<List<String>> personGroupCliques(Map<String, Set<String>> events) {
  final counts = <(String, String), int>{};
  for (final members in events.values) {
    final ids = members.toList()..sort();
    for (var i = 0; i < ids.length; i++) {
      for (var j = i + 1; j < ids.length; j++) {
        final pair = (ids[i], ids[j]);
        counts[pair] = (counts[pair] ?? 0) + 1;
      }
    }
  }
  final neighbours = <String, Set<String>>{};
  for (final entry in counts.entries) {
    if (entry.value < 2) continue;
    (neighbours[entry.key.$1] ??= {}).add(entry.key.$2);
    (neighbours[entry.key.$2] ??= {}).add(entry.key.$1);
  }
  final order = neighbours.keys.toList()
    ..sort((a, b) {
      final degree = neighbours[b]!.length.compareTo(neighbours[a]!.length);
      return degree != 0 ? degree : a.compareTo(b);
    });
  final result = <List<String>>[];
  for (final seed in order) {
    final clique = [seed];
    for (final next in order) {
      if (next != seed && clique.every((p) => neighbours[p]!.contains(next))) {
        clique.add(next);
      }
    }
    clique.sort();
    if (clique.length < 3 || result.any((old) => clique.every(old.contains))) {
      continue;
    }
    result.add(clique);
    if (result.length == 3) break;
  }
  return result;
}
