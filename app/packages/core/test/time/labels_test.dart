// 时间块标签边界、碰撞与降级测试（方案 §5、§8）。
import 'package:test/test.dart';
import 'package:zizhuan_core/time/src/domain/labels.dart';
import 'package:zizhuan_core/time/src/domain/layout.dart';

BlockRect _rect(double x, double w, double top, double height, int depth) =>
    BlockRect(x: x, w: w, top: top, height: height, realHeight: height, depth: depth);
bool _intersects(PlacedLabel a, PlacedLabel b, [double margin = 3]) =>
    a.x - margin < b.x + b.width && b.x < a.x + a.width + margin &&
    a.y - margin < b.y + b.height && b.y < a.y + a.height + margin;

void _inside(PlacedLabel label, BlockRect rect) {
  expect(label.x, greaterThanOrEqualTo(rect.x));
  expect(label.y, greaterThanOrEqualTo(rect.top));
  expect(label.x + label.width, lessThanOrEqualTo(rect.x + rect.w + 0.01));
  expect(label.y + label.height, lessThanOrEqualTo(rect.top + rect.height + 0.01));
}

void main() {
  test('放置的标签互相留出 margin，且位于自己的显示矩形内', () {
    final rects = {
      'a': _rect(0, 180, 0, 80, 0),
      'b': _rect(90, 180, 0, 80, 0),
      'c': _rect(22, 90, 24, 56, 1),
    };
    final variants = {
      for (final id in rects.keys)
        id: const [LabelVariant('two', 60, 32, 0), LabelVariant('one', 48, 18, 6), LabelVariant('title', 36, 18, 22)],
    };
    final placed = placeLabels(rects, variants);
    final visible = placed.values.whereType<PlacedLabel>().toList();
    expect(visible, hasLength(3));
    for (final entry in placed.entries) {
      _inside(entry.value!, rects[entry.key]!);
    }
    for (var i = 0; i < visible.length; i++) {
      for (var j = i + 1; j < visible.length; j++) {
        expect(_intersects(visible[i], visible[j]), isFalse);
      }
    }
  });

  test('宽块优先完整两行，窄块按尺寸降级', () {
    final rects = {'wide': _rect(0, 180, 0, 60, 0), 'narrow': _rect(200, 86, 0, 25, 0)};
    final placed = placeLabels(rects, {
      'wide': const [LabelVariant('two', 70, 32, 0), LabelVariant('one', 55, 18, 6)],
      'narrow': const [LabelVariant('two', 95, 32, 0), LabelVariant('one', 70, 18, 6), LabelVariant('title', 48, 18, 22)],
    });
    expect(placed['wide']!.kind, 'two');
    expect(placed['narrow']!.kind, 'one');
  });

  test('窄而高的块只使用竖排，竖排标签也参加碰撞避让', () {
    final rects = {
      for (var i = 0; i < 8; i++) 'P$i': _rect(i * 31.375, 28.375, 0, 240, 0),
      'Z': _rect(220, 60, 40, 120, 1),
    };
    final variants = {
      for (var i = 0; i < 8; i++) 'P$i': const [LabelVariant('two', 80, 32, 0), LabelVariant('vert', 20, 90, 0)],
      'Z': const [LabelVariant('two', 54, 32, 0), LabelVariant('title', 42, 18, 22)],
    };
    final placed = placeLabels(rects, variants);
    for (var i = 0; i < 8; i++) {
      expect(placed['P$i']!.kind, 'vert');
    }
    final visible = placed.values.whereType<PlacedLabel>().toList();
    for (var i = 0; i < visible.length; i++) {
      for (var j = i + 1; j < visible.length; j++) {
        expect(_intersects(visible[i], visible[j]), isFalse);
      }
    }
  });

  test('原型评审反例：八个 09:00–12:00 块与一个 09:30–10:00 子块标签不重叠', () {
    final items = [
      for (var i = 0; i < 8; i++) LayoutItem('P$i', 540, 720),
      const LayoutItem('Z', 570, 600),
    ];
    final rects = layoutBlocks(items, const LayoutParams(width: 280, pxPerMin: 80 / 60, bandMin: 24, minH: 22));
    final variants = {
      for (var i = 0; i < 8; i++) 'P$i': const [LabelVariant('two', 70, 32, 0), LabelVariant('vert', 18, 90, 0)],
      'Z': const [LabelVariant('two', 68, 32, 0), LabelVariant('one', 55, 18, 6), LabelVariant('title', 35, 18, 22)],
    };
    final placed = placeLabels(rects, variants);
    final visible = placed.values.whereType<PlacedLabel>().toList();
    for (final entry in placed.entries) {
      final label = entry.value;
      if (label != null) _inside(label, rects[entry.key]!);
    }
    for (var i = 0; i < visible.length; i++) {
      for (var j = i + 1; j < visible.length; j++) {
        expect(_intersects(visible[i], visible[j]), isFalse);
      }
    }
  });

  test('没有任何写法放得下时返回 null', () {
    final rects = {'tiny': _rect(0, 20, 0, 22, 0)};
    expect(placeLabels(rects, {'tiny': const [LabelVariant('two', 80, 32, 0)]})['tiny'], isNull);
  });
}
