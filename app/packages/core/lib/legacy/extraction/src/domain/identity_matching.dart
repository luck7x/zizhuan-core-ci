// 事件身份匹配（06 §2.2）：把当前轮次的段与该卡仍有效的事件身份做确定性的全局一对一匹配。
// 结果只取决于输入内容，与传入顺序无关。

class IdentityAnchor {
  const IdentityAnchor(this.key, this.start, this.end);
  final String key;
  final int start, end; // 已映射到当前 revision 的 [start,end)
}

class IdentityMatch {
  IdentityMatch(this.keyOfSegment, this.retired, this.ambiguous);

  /// 每个段沿用的 event_key；null = 需要新建身份。
  final List<String?> keyOfSegment;

  /// 没有匹配到段的旧身份。
  final Set<String> retired;

  /// 归属不唯一的身份（存在同等最优的另一方案让它去别的段，或在"匹配 / 未匹配"之间切换）：
  /// 它上面只针对整件事的覆盖要进 needs_review。
  final Set<String> ambiguous;
}

/// 精确分数（交并比求和后比较，不用浮点相等）。
class _Frac implements Comparable<_Frac> {
  factory _Frac(BigInt n, BigInt d) {
    final g = n.gcd(d); // gcd(0, d) = d → 0 规范成 0/1
    return _Frac._(n ~/ g, d ~/ g);
  }
  _Frac._(this.n, this.d);
  static final zero = _Frac._(BigInt.zero, BigInt.one);
  final BigInt n, d;
  _Frac operator +(_Frac o) => _Frac(n * o.d + o.n * d, d * o.d);
  @override
  int compareTo(_Frac o) => (n * o.d).compareTo(o.n * d);
}

class _Cand {
  _Cand(this.id, this.overlap, this.iou, this.startDiff);
  final int id, overlap, startDiff;
  final _Frac iou;
}

IdentityMatch matchIdentities(List<IdentityAnchor> identities, List<(int, int)> segments) {
  final ids = [...identities]..sort((a, b) => a.key.compareTo(b.key)); // 与传入顺序无关
  final n = segments.length;
  // 候选：重叠 ≥ 身份长度的 50% 且 ≥ 段长度的 50%
  final cands = <List<_Cand>>[
    for (final (s, e) in segments)
      [
        for (var j = 0; j < ids.length; j++)
          if (_overlap(ids[j], s, e) case final ov when ov > 0 && ov * 2 >= ids[j].end - ids[j].start && ov * 2 >= e - s)
            _Cand(j, ov, _Frac(BigInt.from(ov), BigInt.from((ids[j].end - ids[j].start) + (e - s) - ov)), (ids[j].start - s).abs()),
      ],
  ];

  // 两遍深度优先：第一遍找最优（对数、总重叠、总交并比 | 总起点差、稳定键序列）；
  // 第二遍收集"前三项与最优相同"的全部方案里每个身份去过的目的地。
  // lean: 段 ≤ 12、候选通常每段 1–2 个，带"对数上界"剪枝的回溯足够；候选极多时再换位掩码 DP。
  final assign = List<int>.filled(n, -1), used = List<bool>.filled(ids.length, false);
  ({int count, int ov, _Frac iou})? bestPrimary;
  int? bestDiff;
  List<String>? bestKeys;
  List<int>? bestAssign;
  final dests = List.generate(ids.length, (_) => <int>{});
  var collecting = false;

  int cmpPrimary(int count, int ov, _Frac iou) {
    final b = bestPrimary!;
    if (count != b.count) return count.compareTo(b.count);
    if (ov != b.ov) return ov.compareTo(b.ov);
    return iou.compareTo(b.iou);
  }

  void leaf(int count, int ov, _Frac iou, int diff) {
    if (collecting) {
      if (cmpPrimary(count, ov, iou) != 0) return;
      final matched = <int>{};
      for (var i = 0; i < n; i++) {
        if (assign[i] >= 0) {
          dests[assign[i]].add(i);
          matched.add(assign[i]);
        }
      }
      for (var j = 0; j < ids.length; j++) {
        if (!matched.contains(j)) dests[j].add(-1); // 未匹配 ⊥
      }
      return;
    }
    final keys = [for (final a in assign) a < 0 ? '' : ids[a].key]; // 固定长度；'' 是未匹配段的哨兵
    var better = bestPrimary == null;
    if (!better) {
      final c = cmpPrimary(count, ov, iou);
      better = c > 0 || (c == 0 && (diff < bestDiff! || (diff == bestDiff && _lexLess(keys, bestKeys!))));
    }
    if (better) {
      bestPrimary = (count: count, ov: ov, iou: iou);
      bestDiff = diff;
      bestKeys = keys;
      bestAssign = [...assign];
    }
  }

  void dfs(int i, int count, int ov, _Frac iou, int diff) {
    if (bestPrimary != null && count + (n - i) < bestPrimary!.count) return; // 对数已不可能追平
    if (i == n) return leaf(count, ov, iou, diff);
    for (final c in cands[i]) {
      if (used[c.id]) continue;
      used[c.id] = true;
      assign[i] = c.id;
      dfs(i + 1, count + 1, ov + c.overlap, iou + c.iou, diff + c.startDiff);
      used[c.id] = false;
    }
    assign[i] = -1;
    dfs(i + 1, count, ov, iou, diff);
  }

  dfs(0, 0, 0, _Frac.zero, 0);
  collecting = true;
  dfs(0, 0, 0, _Frac.zero, 0);

  final best = bestAssign!;
  final matched = {for (final a in best) if (a >= 0) a};
  return IdentityMatch(
    [for (final a in best) a < 0 ? null : ids[a].key],
    {for (var j = 0; j < ids.length; j++) if (!matched.contains(j)) ids[j].key},
    {for (var j = 0; j < ids.length; j++) if (dests[j].length > 1) ids[j].key},
  );
}

int _overlap(IdentityAnchor a, int s, int e) => (a.end < e ? a.end : e) - (a.start > s ? a.start : s);

bool _lexLess(List<String> a, List<String> b) {
  for (var i = 0; i < a.length; i++) {
    final c = a[i].compareTo(b[i]);
    if (c != 0) return c < 0;
  }
  return false;
}
