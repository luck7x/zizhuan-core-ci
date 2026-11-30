// 一天整理条目的稳定身份（docs/day-layer-plan.md §4.2，D3a）：重跑后新条目按来源继承旧条目的 id。纯函数，不读库。
// 分数 = 两边有效来源的交集总长 ÷ 并集总长（旧条目的失效来源计入并集、不计入交集）；两轮互为最优；
// 拆合识别与继承阈值分开；有未撤销人工修改的旧条目要更高的分数、不能被拆合、不能有失效来源。

/// 一段来源：卡片原文坐标 [start, end)。
typedef SceneSpan = ({String card, int start, int end});

class OldScene {
  const OldScene(this.id, this.kind, {required this.active, required this.sources, this.staleSources = const [], this.hasOverrides = false});
  final String id, kind;
  final bool active; // false = gone
  final List<SceneSpan> sources; // 有效来源
  final List<SceneSpan> staleSources; // 失效来源：正文改后搬不动、卡片移到别的日子
  final bool hasOverrides; // 有未撤销的人工修改（ok / needs_review / orphaned 都算）
}

class NewScene {
  const NewScene(this.kind, this.sources);
  final String kind;
  final List<SceneSpan> sources;
}

class SceneMatch {
  const SceneMatch(this.inherited, this.gone, this.review, this.recovered);

  /// 与新条目一一对应：继承的旧 id，null = 新建。
  final List<String?> inherited;

  /// 本次变成 gone 的旧 active 条目。
  final Set<String> gone;

  /// 没能继承、它的人工修改要转 needs_review 的旧条目。
  final Set<String> review;

  /// 第二轮从 gone 找回、带人工修改的旧条目：修改不自动恢复，要逐条核对锚点（[anchorScore]）。
  final Set<String> recovered;
}

const inheritThreshold = 0.5, protectedThreshold = 0.8, splitShare = 0.1;

/// 按卡合并重叠或相邻的区间，按卡、起点排好。
Map<String, List<(int, int)>> mergeSpans(Iterable<SceneSpan> spans) {
  final byCard = <String, List<(int, int)>>{};
  for (final s in spans) {
    if (s.end > s.start) byCard.putIfAbsent(s.card, () => []).add((s.start, s.end));
  }
  return {
    for (final e in byCard.entries)
      e.key: () {
        final xs = e.value..sort((a, b) => a.$1 != b.$1 ? a.$1.compareTo(b.$1) : a.$2.compareTo(b.$2));
        final out = <(int, int)>[];
        for (final x in xs) {
          if (out.isNotEmpty && x.$1 <= out.last.$2) {
            if (x.$2 > out.last.$2) out[out.length - 1] = (out.last.$1, x.$2);
          } else {
            out.add(x);
          }
        }
        return out;
      }(),
  };
}

int _length(Map<String, List<(int, int)>> m) => m.values.expand((xs) => xs).fold(0, (n, x) => n + x.$2 - x.$1);

int _intersect(Map<String, List<(int, int)>> a, Map<String, List<(int, int)>> b) {
  var n = 0;
  for (final card in a.keys) {
    final ys = b[card];
    if (ys == null) continue;
    for (final x in a[card]!) {
      for (final y in ys) {
        final lo = x.$1 > y.$1 ? x.$1 : y.$1, hi = x.$2 < y.$2 ? x.$2 : y.$2;
        if (hi > lo) n += hi - lo;
      }
    }
  }
  return n;
}

/// [a] 去掉 [b] 覆盖的部分（按卡）。
Map<String, List<(int, int)>> _subtract(Map<String, List<(int, int)>> a, Map<String, List<(int, int)>> b) => {
      for (final e in a.entries)
        e.key: () {
          var xs = e.value;
          for (final y in b[e.key] ?? const <(int, int)>[]) {
            xs = [
              for (final x in xs) ...[
                if (x.$1 < y.$1) (x.$1, x.$2 < y.$1 ? x.$2 : y.$1),
                if (x.$2 > y.$2) (x.$1 > y.$2 ? x.$1 : y.$2, x.$2),
              ],
            ];
          }
          return xs;
        }(),
    };

/// 分数：[fresh] 与 [old] 的交集 ÷ [fresh]、[old]、[oldStale] 三者的并集；都为空时 0。
double spanScore(Iterable<SceneSpan> fresh, Iterable<SceneSpan> old, [Iterable<SceneSpan> oldStale = const []]) {
  final a = mergeSpans(fresh), b = mergeSpans(old);
  final union = _length(mergeSpans([...fresh, ...old, ...oldStale]));
  return union == 0 ? 0 : _intersect(a, b) / union;
}

/// 人工修改的锚点与条目当前来源的分数（找回后逐条核对，≥ [protectedThreshold] 才恢复）。
double anchorScore(Iterable<SceneSpan> anchor, Iterable<SceneSpan> sources) => spanScore(sources, anchor);

SceneMatch matchScenes(List<OldScene> old, List<NewScene> fresh) {
  final newMerged = [for (final n in fresh) mergeSpans(n.sources)];
  final oldAll = [for (final o in old) mergeSpans([...o.sources, ...o.staleSources])];
  final oldOk = [for (final o in old) mergeSpans(o.sources)];
  final score = [
    for (var i = 0; i < fresh.length; i++)
      [for (var j = 0; j < old.length; j++) fresh[i].kind == old[j].kind ? spanScore(fresh[i].sources, old[j].sources, old[j].staleSources) : 0.0],
  ];
  // 拆合识别按配对判断真实的结构变化（不按历史重叠计数）：
  // 被拆 = 旧条目没被配对新条目覆盖的部分里，被其他同类新条目拿走的 ≥ 旧条目全部来源（含失效）的 10%；
  // 合并 = 配对新条目没被旧条目覆盖的部分里，来自本轮其他同类旧条目的 ≥ 新条目来源的 10%。
  bool splitFrom(int i, int j) {
    final total = _length(oldAll[j]);
    if (total == 0) return false;
    final others = mergeSpans([for (var k = 0; k < fresh.length; k++) if (k != i && fresh[k].kind == old[j].kind) ...fresh[k].sources]);
    return _intersect(_subtract(oldOk[j], newMerged[i]), others) / total >= splitShare;
  }

  bool mergedInto(int i, int j, List<int> roundOlds) {
    final total = _length(newMerged[i]);
    if (total == 0) return false;
    final others = mergeSpans([for (final k in roundOlds) if (k != j && old[k].kind == fresh[i].kind) ...old[k].sources]);
    return _intersect(_subtract(newMerged[i], oldOk[j]), others) / total >= splitShare;
  }

  final inherited = List<String?>.filled(fresh.length, null);
  final taken = <int>{}, recovered = <String>{};

  // 在候选集合里取唯一最高分；并列或低于门槛 → null
  int? best(List<double> xs, Iterable<int> among) {
    int? at;
    var top = -1.0, tie = false;
    for (final k in among) {
      if (xs[k] > top) {
        top = xs[k];
        at = k;
        tie = false;
      } else if (xs[k] == top) {
        tie = true;
      }
    }
    return at == null || tie || top < inheritThreshold ? null : at;
  }

  void round(bool active) {
    final olds = [for (var j = 0; j < old.length; j++) if (old[j].active == active && !taken.contains(j)) j];
    final news = [for (var i = 0; i < fresh.length; i++) if (inherited[i] == null) i];
    final pairs = <(int, int)>[];
    for (final i in news) {
      final j = best(score[i], olds);
      if (j == null) continue;
      final back = best([for (var k = 0; k < fresh.length; k++) score[k][j]], news);
      if (back == i) pairs.add((i, j));
    }
    for (final (i, j) in pairs) {
      final o = old[j];
      if (o.hasOverrides && (score[i][j] < protectedThreshold || splitFrom(i, j) || mergedInto(i, j, olds) || o.staleSources.isNotEmpty)) {
        taken.add(j); // 不继承：这个旧条目的人工修改转 needs_review
        continue;
      }
      inherited[i] = o.id;
      taken.add(j);
      if (!active && o.hasOverrides) recovered.add(o.id);
    }
  }

  round(true);
  round(false);
  final inheritedIds = inherited.whereType<String>().toSet();
  return SceneMatch(
    inherited,
    {for (final o in old) if (o.active && !inheritedIds.contains(o.id)) o.id},
    {for (final o in old) if (o.hasOverrides && !inheritedIds.contains(o.id)) o.id},
    recovered,
  );
}
