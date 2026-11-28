// 时间块标签位置搜索（方案 §5；移植原型 placeLabels）。
import 'dart:math' as math;

import 'layout.dart';

class LabelVariant {
  const LabelVariant(this.kind, this.width, this.height, this.penalty);
  final String kind;
  final double width, height, penalty;
}

class PlacedLabel {
  const PlacedLabel({required this.kind, required this.x, required this.y, required this.width, required this.height});
  final String kind;
  final double x, y, width, height;
}

class _Box {
  const _Box(this.left, this.top, this.right, this.bottom);
  final double left, top, right, bottom;
  bool intersects(_Box other) => left < other.right && other.left < right && top < other.bottom && other.top < bottom;
}

Map<String, PlacedLabel?> placeLabels(
  Map<String, BlockRect> rects,
  Map<String, List<LabelVariant>> variants, {
  double snapX = 12,
  double snapY = 4,
  double pad = 3,
  double margin = 3,
  double coverCost = 18,
  double rightWeight = 0.35,
  int maxCandidates = 400,
}) {
  assert(snapX > 0 && snapY > 0 && pad >= 0 && margin >= 0 && maxCandidates > 0);
  final ids = rects.keys.toList()
    ..sort((a, b) {
      final ra = rects[a]!;
      final rb = rects[b]!;
      final depth = ra.depth.compareTo(rb.depth);
      if (depth != 0) return depth;
      final top = ra.top.compareTo(rb.top);
      return top != 0 ? top : a.compareTo(b);
    });
  final placed = <_Box>[];
  final output = <String, PlacedLabel?>{};

  for (final id in ids) {
    final rect = rects[id]!;
    final candidates = (variants[id] ?? const <LabelVariant>[]).where((v) {
      final verticalOnly = rect.w < 40 && rect.height > 56;
      return verticalOnly ? v.kind == 'vert' : v.kind != 'vert';
    }).toList();
    if (candidates.isEmpty) {
      output[id] = null;
      continue;
    }

    int gridCount(LabelVariant v) {
      if (v.width > rect.w - 2 * pad || v.height > rect.height || v.width < 0 || v.height < 0) return 0;
      final padY = math.max(0.0, math.min(pad, (rect.height - v.height) / 2));
      final y0 = rect.top + padY;
      final yLast = rect.top + rect.height - padY - v.height;
      final nx = ((rect.x + rect.w - pad - v.width - (rect.x + pad)) / snapX).floor() + 1;
      final ny = ((yLast - y0) / snapY).floor() + 1;
      return math.max(0, nx) * math.max(0, ny);
    }

    final totalPoints = candidates.fold<int>(0, (sum, v) => sum + gridCount(v));
    final stepScale = totalPoints > maxCandidates ? math.sqrt(totalPoints / maxCandidates).ceil() : 1;
    final stepX = snapX * stepScale;
    final stepY = snapY * stepScale;
    PlacedLabel? best;
    _Box? bestBox;
    var bestCost = double.infinity;

    for (final variant in candidates) {
      final width = variant.width;
      final height = variant.height;
      if (gridCount(variant) == 0) continue;
      final padY = math.max(0.0, math.min(pad, (rect.height - height) / 2));
      final y0 = rect.top + padY;
      final yEnd = rect.top + rect.height - padY - height;
      final x0 = rect.x + pad;
      final xEnd = rect.x + rect.w - pad - width;
      for (var y = y0; y <= yEnd + 0.01; y += stepY) {
        for (var x = x0; x <= xEnd + 0.01; x += stepX) {
          final box = _Box(x, y, x + width, y + height);
          final padded = _Box(x - margin, y - margin, x + width + margin, y + height + margin);
          if (placed.any((old) => old.intersects(padded))) continue;
          final coversDeeper = rects.entries.any((entry) =>
              entry.key != id && entry.value.depth > rect.depth &&
              box.intersects(_Box(entry.value.x, entry.value.top, entry.value.x + entry.value.w, entry.value.top + entry.value.height)));
          final cost = (y - rect.top) + rightWeight * (x - rect.x) + (coversDeeper ? coverCost : 0) + variant.penalty;
          if (cost < bestCost) {
            bestCost = cost;
            best = PlacedLabel(kind: variant.kind, x: x, y: y, width: width, height: height);
            bestBox = box;
          }
        }
      }
    }
    output[id] = best;
    if (bestBox != null) placed.add(bestBox);
  }
  return output;
}
