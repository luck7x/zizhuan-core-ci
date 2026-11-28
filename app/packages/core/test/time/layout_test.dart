// 时间块混合排版测试（方案 §4、§8；原型参数 80px/小时）。
import 'dart:math';

import 'package:test/test.dart';
import 'package:zizhuan_core/time/src/domain/layout.dart';

const _params = LayoutParams(width: 280, pxPerMin: 80 / 60, bandMin: 24, minH: 22);
LayoutItem _item(String id, int start, int end) => LayoutItem(id, start.toDouble(), end.toDouble());
Map<String, BlockRect> _layout(List<LayoutItem> items, [LayoutParams params = _params]) => layoutBlocks(items, params);
void _matches(Map<String, BlockRect> rects, String id, double x, double w, {double tolerance = 1}) {
  expect(rects[id]!.x, closeTo(x, tolerance), reason: '$id.x');
  expect(rects[id]!.w, closeTo(w, tolerance), reason: '$id.w');
}

double _ve(LayoutItem item) => max(item.end, item.start + 22 / (80 / 60));
bool _overlaps(LayoutItem a, LayoutItem b) => a.start < _ve(b) && b.start < _ve(a);

void _hardConstraints(List<LayoutItem> items, Map<String, BlockRect> rects, double width) {
  for (final item in items) {
    final r = rects[item.id]!;
    expect(r.w, greaterThan(0), reason: '${item.id} width');
    expect(r.x, greaterThanOrEqualTo(-0.5), reason: '${item.id} left');
    expect(r.x + r.w, lessThanOrEqualTo(width + 0.5), reason: '${item.id} right');
  }
  for (var i = 0; i < items.length; i++) {
    for (var j = i + 1; j < items.length; j++) {
      final a = items[i], b = items[j];
      if (!_overlaps(a, b)) continue;
      final ra = rects[a.id]!, rb = rects[b.id]!;
      if (ra.x + ra.w <= rb.x + 0.5 || rb.x + rb.w <= ra.x + 0.5) continue;
      final lower = ra.depth <= rb.depth ? a : b;
      final upper = identical(lower, a) ? b : a;
      final lowRect = rects[lower.id]!, upRect = rects[upper.id]!;
      expect(upRect.depth, greaterThan(lowRect.depth), reason: '${lower.id}/${upper.id} must be layered');
      expect(upper.start, greaterThanOrEqualTo(lower.start - 0.5));
      expect(_ve(upper), lessThanOrEqualTo(_ve(lower) + 0.5));
      expect(upRect.x, greaterThanOrEqualTo(lowRect.x + 22 - 0.5));
    }
  }
}

void main() {
  test('原型链式场景：两列，第三块复用左列', () {
    final items = [_item('1', 540, 600), _item('2', 570, 630), _item('3', 615, 660)];
    final r = _layout(items);
    _matches(r, '1', 0, 139);
    _matches(r, '2', 142, 139);
    _matches(r, '3', 0, 139);
    expect(r['3']!.depth, 0);
  });

  test('五件事并行：左右两列平衡，短子块复用列', () {
    final items = [
      _item('1', 540, 720), _item('2', 555, 690), _item('3', 585, 600), _item('4', 600, 620), _item('5', 610, 660),
    ];
    final r = _layout(items);
    _matches(r, '1', 0, 139);
    _matches(r, '2', 142, 139);
    _matches(r, '3', 22, 117);
    _matches(r, '4', 164, 117);
    _matches(r, '5', 22, 117);
  });

  test('短块密集时长块仍满宽', () {
    final items = [
      _item('1', 540, 720), _item('2', 570, 575), _item('3', 580, 585), _item('4', 590, 600), _item('5', 605, 610),
    ];
    final r = _layout(items);
    _matches(r, '1', 0, 280);
    expect(r['1']!.depth, 0);
  });

  test('跨窗口裁切后不足五分钟的片段仍有最小显示高度', () {
    final r = _layout([_item('tail', 0, 3)]);
    expect(r['tail']!.realHeight, closeTo(4, 0.01));
    expect(r['tail']!.height, 22);
    expect(r['tail']!.w, 280);
  });

  test('逐个添加时「上课」与「写代码」并排', () {
    final items = [
      _item('1', 540, 690), _item('2', 580, 600), _item('3', 610, 680),
      _item('4', 540, 565), _item('5', 630, 645), _item('6', 660, 750),
    ];
    final r = _layout(items);
    _matches(r, '1', 0, 139);
    _matches(r, '6', 142, 139);
    expect(r['1']!.depth, 0);
    expect(r['6']!.depth, 0);
  });

  test('评审反例：部分时间重叠时不容忍横向遮挡', () {
    final items = [_item('A', 550, 660), _item('B', 590, 670), _item('C', 660, 800)];
    final r = _layout(items);
    _matches(r, 'A', 0, 139);
    _matches(r, 'B', 142, 139);
    _matches(r, 'C', 0, 139);
    _hardConstraints(items, r, 280);
  });

  test('评审反例：14 层错开开始仍限制最大深度并满足硬约束', () {
    final items = [for (var i = 0; i < 14; i++) _item(String.fromCharCode(65 + i), (i ~/ 2) * 60 + (i.isOdd ? 30 : 0), 720)];
    final r = _layout(items);
    expect(r.values.map((e) => e.depth).reduce(max), lessThanOrEqualTo(3));
    _hardConstraints(items, r, 280);
  });

  test('评审反例：后代被挤后仍保持正宽与包含关系', () {
    final items = [_item('A', 630, 810), _item('B', 650, 690), _item('C', 660, 770), _item('D', 670, 740)];
    final r = _layout(items);
    _matches(r, 'A', 0, 91);
    _matches(r, 'B', 94, 91);
    _matches(r, 'C', 22, 69);
    _matches(r, 'D', 189, 91);
    _hardConstraints(items, r, 280);
  });

  test('固定种子随机压力：200 组 × 12 块满足全部几何约束', () {
    final random = Random(7919);
    for (var group = 0; group < 200; group++) {
      final items = [
        for (var i = 0; i < 12; i++)
          () {
            final start = 360 + random.nextInt(120) * 5;
            final end = start + (1 + random.nextInt(30)) * 5;
            return _item('R$i', start, end);
          }(),
      ];
      _hardConstraints(items, _layout(items), 280);
    }
  });

  test('输入顺序不影响布局，首尾相接不算重叠', () {
    final items = [
      _item('a', 540, 620), _item('b', 570, 640), _item('c', 600, 650), _item('d', 640, 700),
    ];
    final a = _layout(items), b = _layout(items.reversed.toList());
    for (final id in a.keys) {
      expect(b[id]!.x, closeTo(a[id]!.x, 0.01));
      expect(b[id]!.w, closeTo(a[id]!.w, 0.01));
      expect(b[id]!.depth, a[id]!.depth);
    }
    final touching = [_item('first', 540, 570), _item('second', 570, 600)];
    final r = _layout(touching);
    expect(r['first']!.depth, 0);
    expect(r['second']!.depth, 0);
    _matches(r, 'first', 0, 280);
    _matches(r, 'second', 0, 280);
  });

  test('60 块同刻开始及超过预算的重叠组保持硬约束', () {
    final simultaneous = [for (var i = 0; i < 60; i++) _item('S${i.toString().padLeft(2, '0')}', 540, 600 + (i % 3) * 60)];
    _hardConstraints(simultaneous, _layout(simultaneous), 280);

    final overBudget = [for (var i = 0; i < 45; i++) _item('B${i.toString().padLeft(2, '0')}', i * 3, 200)];
    final r = _layout(overBudget, const LayoutParams(
      width: 280, pxPerMin: 80 / 60, bandMin: 24, minH: 22, groupBudget: 40,
    ));
    _hardConstraints(overBudget, r, 280);
  });
}
