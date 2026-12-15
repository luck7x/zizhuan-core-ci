// 按对核对的几次独立结论（relation_beliefs.votes_json，v24；docs/person-knowledge-plan.md §4.1），纯函数。
import 'dart:convert';

/// 存下来的几次核对：全部一致（或 v24 之前只核对过一次、没有记录）算定了；没定时给出最该问的说法——出现最多的非 none 分类里的第一个。
({bool settled, ({String category, String label})? proposal}) readVotes(String votesJson) {
  final votes = [for (final v in jsonDecode(votesJson) as List) (category: (v as Map)['category'] as String, label: v['label'] as String)];
  if (votes.every((v) => v.category == votes.first.category)) return (settled: true, proposal: null);
  final real = [for (final v in votes) if (v.category != 'none') v];
  if (real.isEmpty) return (settled: false, proposal: null);
  final count = <String, int>{};
  for (final v in real) {
    count[v.category] = (count[v.category] ?? 0) + 1;
  }
  final top = real.map((v) => v.category).reduce((x, y) => count[y]! > count[x]! ? y : x);
  return (settled: false, proposal: real.firstWhere((v) => v.category == top));
}
