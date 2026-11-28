// 时间块混合排版（方案 §4；移植原型 lanes/geometry/hybrid）。
import 'dart:math' as math;

class LayoutItem {
  const LayoutItem(this.id, this.start, this.end);
  final String id;
  final double start, end;
}

class LayoutParams {
  const LayoutParams({
    required this.width,
    this.pxPerMin = 64 / 60,
    this.minH = 22,
    this.bandMin = 30,
    this.indent = 22,
    this.minW = 76,
    this.hardMin = 24,
    this.maxDepth = 3,
    this.groupBudget = 40,
  });
  final double width, pxPerMin, minH, bandMin, indent, minW, hardMin;
  final int maxDepth, groupBudget;
}

class BlockRect {
  const BlockRect({required this.x, required this.w, required this.top, required this.height, required this.realHeight, required this.depth});
  final double x, w, top, height, realHeight;
  final int depth;
}

class _Slot {
  _Slot({required this.parent, required this.depth, required this.members});
  final String? parent;
  final int depth;
  final List<LayoutItem> members;
  _Slot copy() => _Slot(parent: parent, depth: depth, members: [...members]);
}

class _LaneGroup {
  const _LaneGroup({required this.x0, required this.colW, required this.gap, required this.lanes});
  final double x0, colW, gap;
  final List<List<LayoutItem>> lanes;
  int get count => lanes.length;
}

class _RectInfo {
  const _RectInfo({required this.rect, required this.lane, required this.span, required this.group});
  final BlockRect rect;
  final int lane, span;
  final _LaneGroup group;
}

class _Landing {
  const _Landing.stack(this.block) : side = false, slot = -1;
  const _Landing.side(this.slot) : side = true, block = null;
  final bool side;
  final int slot;
  final String? block;
  String get key => side ? 'j$slot' : 's$block';
}

class _Candidate {
  const _Candidate(this.slots, this.x, this.minW, this.shrink);
  final List<_Slot> slots;
  final double x, minW, shrink;
}

double _displayEnd(LayoutItem b, LayoutParams p) => math.max(b.end, b.start + p.minH / p.pxPerMin);
bool _overlaps(LayoutItem a, LayoutItem b, LayoutParams p) => a.start < _displayEnd(b, p) && b.start < _displayEnd(a, p);
int _itemOrder(LayoutItem a, LayoutItem b, LayoutParams p) {
  final byStart = a.start.compareTo(b.start);
  if (byStart != 0) return byStart;
  final byDuration = (_displayEnd(b, p) - b.start).compareTo(_displayEnd(a, p) - a.start);
  return byDuration != 0 ? byDuration : a.id.compareTo(b.id);
}

Map<String, BlockRect> layoutBlocks(List<LayoutItem> items, LayoutParams p) {
  assert(p.width > 0 && p.pxPerMin > 0 && p.minH > 0);
  assert(items.map((e) => e.id).toSet().length == items.length, 'LayoutItem.id 必须唯一');
  final sorted = [...items]..sort((a, b) => _itemOrder(a, b, p));
  final itemById = {for (final b in sorted) b.id: b};

  // 先按显示区间计算连通组大小，超预算时跳过逐落点评分。
  final groupSize = <String, int>{};
  var group = <LayoutItem>[];
  var groupEnd = double.negativeInfinity;
  void flushGroup() {
    for (final b in group) {
      groupSize[b.id] = group.length;
    }
    group = [];
  }

  for (final b in sorted) {
    if (group.isNotEmpty && b.start >= groupEnd) flushGroup();
    group.add(b);
    groupEnd = math.max(groupEnd, _displayEnd(b, p));
  }
  if (group.isNotEmpty) flushGroup();

  Map<String, _RectInfo> geometry(List<_Slot> slots, {required bool borrow}) {
    final children = <String, List<_Slot>>{};
    for (final slot in slots) {
      if (slot.parent != null) children.putIfAbsent(slot.parent!, () => []).add(slot);
    }

    List<LayoutItem> subtree(LayoutItem block) {
      final result = <LayoutItem>[block];
      for (final child in children[block.id] ?? const <_Slot>[]) {
        for (final member in child.members) {
          result.addAll(subtree(member));
        }
      }
      return result;
    }

    final out = <String, _RectInfo>{};
    for (final slot in slots) {
      var x0 = 0.0;
      var x1 = p.width;
      if (slot.parent != null) {
        final parent = out[slot.parent!]!;
        final parentRect = parent.rect;
        final lanes = parent.group;
        x0 = parentRect.x + p.indent;
        x1 = parentRect.x + parentRect.w;
        if (borrow) {
          final s0 = slot.members.map((m) => m.start).reduce(math.min);
          final e0 = slot.members.map((m) => _displayEnd(m, p)).reduce(math.max);
          for (var j = parent.lane + parent.span; j < lanes.count; j++) {
            final occupied = lanes.lanes[j].any((member) => subtree(member).any((child) => child.start < e0 && s0 < _displayEnd(child, p)));
            if (occupied) break;
            x1 = lanes.x0 + j * (lanes.colW + lanes.gap) + lanes.colW;
          }
        }
      }
      final laneItems = [...slot.members]..sort((a, b) => _itemOrder(a, b, p));
      var connected = <LayoutItem>[];
      var connectedEnd = double.negativeInfinity;

      void flushLanes() {
        if (connected.isEmpty) return;
        final laneEnds = <double>[];
        final lanes = <List<LayoutItem>>[];
        final laneOf = <String, int>{};
        for (final b in connected) {
          var lane = laneEnds.indexWhere((end) => end <= b.start);
          if (lane < 0) {
            lane = laneEnds.length;
            laneEnds.add(0);
            lanes.add(<LayoutItem>[]);
          }
          laneEnds[lane] = _displayEnd(b, p);
          laneOf[b.id] = lane;
          lanes[lane].add(b);
        }
        final n = laneEnds.length;
        final gap = math.min(3.0, (x1 - x0) / (8 * n));
        final colW = (x1 - x0 - gap * (n - 1)) / n;
        final laneGroup = _LaneGroup(x0: x0, colW: colW, gap: gap, lanes: lanes);
        for (final b in connected) {
          final lane = laneOf[b.id]!;
          var span = 1;
          while (lane + span < n && !lanes[lane + span].any((other) => _overlaps(other, b, p))) {
            span++;
          }
          final x = x0 + lane * (colW + gap);
          final w = colW * span + gap * (span - 1);
          final realHeight = (b.end - b.start) * p.pxPerMin;
          final height = math.max(p.minH, realHeight);
          out[b.id] = _RectInfo(
            rect: BlockRect(x: x, w: w, top: b.start * p.pxPerMin, height: height, realHeight: realHeight, depth: slot.depth),
            lane: lane,
            span: span,
            group: laneGroup,
          );
        }
        connected = [];
      }

      for (final b in laneItems) {
        if (connected.isNotEmpty && b.start >= connectedEnd) flushLanes();
        connected.add(b);
        connectedEnd = math.max(connectedEnd, _displayEnd(b, p));
      }
      flushLanes();
    }
    return out;
  }

  bool hardValid(Map<String, _RectInfo> rects, {required bool stacked}) => rects.values.every((r) =>
      (!stacked || r.rect.w >= p.hardMin) && r.rect.w > 0 && r.rect.x >= -0.5 && r.rect.x + r.rect.w <= p.width + 0.5);

  List<_Slot> slots = [];
  for (final b in sorted) {
    final slotOf = <String, int>{};
    for (var i = 0; i < slots.length; i++) {
      for (final member in slots[i].members) {
        slotOf[member.id] = i;
      }
    }
    final over = sorted.where((old) => slotOf.containsKey(old.id) && _overlaps(old, b, p)).toList();
    if (over.isEmpty) {
      slots.add(_Slot(parent: null, depth: 0, members: [b]));
      continue;
    }

    final covered = <String>{};
    for (final q in over) {
      var parent = slots[slotOf[q.id]!].parent;
      while (parent != null) {
        covered.add(parent);
        parent = slots[slotOf[parent]!].parent;
      }
    }
    final leaves = over.where((q) => !covered.contains(q.id)).toList();
    final current = geometry(slots, borrow: false);

    _Candidate? trialFor(_Landing landing) {
      final next = slots.map((slot) => slot.copy()).toList();
      if (landing.side) {
        next[landing.slot].members.add(b);
      } else {
        final parent = itemById[landing.block!]!;
        next.add(_Slot(parent: parent.id, depth: slots[slotOf[parent.id]!].depth + 1, members: [b]));
      }
      final rects = geometry(next, borrow: false);
      if (!hardValid(rects, stacked: !landing.side)) return null;
      final shrunk = rects.keys.where((id) => id != b.id && current.containsKey(id) && rects[id]!.rect.w < current[id]!.rect.w - 0.5).toList();
      var minW = rects[b.id]!.rect.w;
      var shrink = 0.0;
      for (final id in shrunk) {
        final oldW = current[id]!.rect.w;
        final newW = rects[id]!.rect.w;
        minW = math.min(minW, newW);
        shrink += (oldW - newW) * (_displayEnd(itemById[id]!, p) - itemById[id]!.start);
      }
      return _Candidate(next, rects[b.id]!.rect.x, minW, shrink);
    }

    final options = <_Landing>[];
    for (final leaf in leaves) {
      final leafSlot = slots[slotOf[leaf.id]!];
      if (b.start - leaf.start >= p.bandMin &&
          _displayEnd(b, p) <= _displayEnd(leaf, p) &&
          leafSlot.depth + 1 <= p.maxDepth) {
        options.add(_Landing.stack(leaf.id));
      }
      var block = leaf;
      while (true) {
        final index = slotOf[block.id]!;
        final parentId = slots[index].parent;
        if (parentId == null || _displayEnd(b, p) <= _displayEnd(itemById[parentId]!, p)) {
          options.add(_Landing.side(index));
        }
        if (parentId == null) break;
        block = itemById[parentId]!;
      }
    }

    final budgetExceeded = (groupSize[b.id] ?? 0) > p.groupBudget;
    _Candidate? best;
    if (budgetExceeded) {
      // 超预算时只尝试叶子顺序里的第一个可行叠层落点。
      for (final leaf in leaves) {
        if (b.start - leaf.start < p.bandMin ||
            _displayEnd(b, p) > _displayEnd(leaf, p) ||
            slots[slotOf[leaf.id]!].depth + 1 > p.maxDepth) {
          continue;
        }
        final candidate = trialFor(_Landing.stack(leaf.id));
        if (candidate != null) {
          best = candidate;
          break;
        }
      }
    } else {
      final seen = <String>{};
      for (final option in options) {
        if (!seen.add(option.key)) continue;
        final candidate = trialFor(option);
        if (candidate == null) continue;
        final old = best;
        if (old == null) {
          best = candidate;
          continue;
        }
        final candidateReadable = candidate.minW >= p.minW;
        final oldReadable = old.minW >= p.minW;
        final better = candidateReadable != oldReadable
            ? candidateReadable
            : !candidateReadable
                ? candidate.minW > old.minW
                : (candidate.shrink - old.shrink).abs() > 1
                    ? candidate.shrink < old.shrink
                    : candidate.x < old.x - 0.5;
        if (better) best = candidate;
      }
    }

    if (best == null) {
      var root = leaves.first;
      while (slots[slotOf[root.id]!].parent != null) {
        root = itemById[slots[slotOf[root.id]!].parent!]!;
      }
      final rootSlot = slotOf[root.id]!;
      final fallback = slots.map((slot) => slot.copy()).toList();
      fallback[rootSlot].members.add(b);
      // 并排兜底宽度只需为正；保留硬约束同时，确保父块收窄后已有子槽仍可显示。
      final fallbackRects = geometry(fallback, borrow: false);
      assert(hardValid(fallbackRects, stacked: false), '并排兜底必须满足几何硬约束');
      best = _Candidate(fallback, fallbackRects[b.id]!.rect.x, fallbackRects[b.id]!.rect.w, 0);
    }
    slots = best.slots;
  }

  final finalGeometry = geometry(slots, borrow: true);
  assert(hardValid(finalGeometry, stacked: false), '布局必须满足几何硬约束');
  return {
    for (final entry in finalGeometry.entries) entry.key: entry.value.rect,
  };
}
