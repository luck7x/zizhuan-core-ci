import 'dart:math';

import 'package:test/test.dart';
import 'package:zizhuan_core/legacy/extraction/src/domain/identity_matching.dart';

IdentityAnchor a(String k, int s, int e) => IdentityAnchor(k, s, e);

void main() {
  test('完全相同：逐段沿用，无歧义', () {
    final m = matchIdentities([a('x', 0, 9), a('y', 9, 18)], [(0, 9), (9, 18)]);
    expect(m.keyOfSegment, ['x', 'y']);
    expect(m.retired, isEmpty);
    expect(m.ambiguous, isEmpty);
  });
  test('前面插入两个字（锚点已映射）：靠重叠沿用', () {
    final m = matchIdentities([a('x', 2, 11), a('y', 11, 20)], [(0, 11), (11, 20)]);
    expect(m.keyOfSegment, ['x', 'y']);
    expect(m.ambiguous, isEmpty);
  });
  test('一段拆成三段（每段只占 33%）：旧身份退役，三段都新建', () {
    final m = matchIdentities([a('x', 0, 12)], [(0, 4), (4, 8), (8, 12)]);
    expect(m.keyOfSegment, [null, null, null]);
    expect(m.retired, {'x'});
    expect(m.ambiguous, isEmpty);
  });
  test('6/4 拆分：只有长的一半够 50%，沿用它，无歧义', () {
    final m = matchIdentities([a('x', 0, 10)], [(0, 6), (6, 10)]);
    expect(m.keyOfSegment, ['x', null]);
    expect(m.ambiguous, isEmpty);
  });
  test('平分成两段：沿用起点相同的左半，但有歧义', () {
    final m = matchIdentities([a('x', 0, 10)], [(0, 5), (5, 10)]);
    expect(m.keyOfSegment, ['x', null]);
    expect(m.ambiguous, {'x'});
  });
  test('恰好 50% 边界算候选，差一个字就不算', () {
    expect(matchIdentities([a('x', 0, 10)], [(5, 10)]).keyOfSegment, ['x']);
    expect(matchIdentities([a('x', 0, 11)], [(6, 11)]).keyOfSegment, [null]);
  });
  test('两段合并成一段：两个身份各占一半，取起点相同的左身份，右身份退役，两者都有歧义', () {
    final m = matchIdentities([a('x', 0, 4), a('y', 4, 8)], [(0, 8)]);
    expect(m.keyOfSegment, ['x']);
    expect(m.retired, {'y'});
    expect(m.ambiguous, {'x', 'y'});
  });
  test('重复文字在不同位置：按区间匹配，不串位', () {
    // "好的。好的。"：两段文字相同
    final m = matchIdentities([a('first', 0, 3), a('second', 3, 6)], [(0, 3), (3, 6)]);
    expect(m.keyOfSegment, ['first', 'second']);
    expect(m.ambiguous, isEmpty);
  });
  test('重叠锚点 X=[4,12)、Y=[0,8) 对 A=[4,8)、B=[8,12)：全局最优保留两个身份（贪心会丢 Y）', () {
    final m = matchIdentities([a('X', 4, 12), a('Y', 0, 8)], [(4, 8), (8, 12)]);
    expect(m.keyOfSegment, ['Y', 'X']);
    expect(m.retired, isEmpty);
    expect(m.ambiguous, isEmpty, reason: '两个身份都保留的方案只有这一个');
  });
  test('两个锚点完全相同的旧身份对一个段：按稳定键取一个，两者都有歧义（匹配 ↔ 未匹配）', () {
    final m = matchIdentities([a('k2', 0, 6), a('k1', 0, 6)], [(0, 6)]);
    expect(m.keyOfSegment, ['k1']);
    expect(m.retired, {'k2'});
    expect(m.ambiguous, {'k1', 'k2'});
  });
  test('没有旧身份 / 没有段', () {
    expect(matchIdentities([], [(0, 3)]).keyOfSegment, [null]);
    final m = matchIdentities([a('x', 0, 3)], []);
    expect(m.keyOfSegment, isEmpty);
    expect(m.retired, {'x'});
  });

  test('属性：结果与传入顺序无关；一对一；沿用的都满足双向 50%', () {
    final rnd = Random(7);
    for (var round = 0; round < 500; round++) {
      // 随机切段 + 随机（可能重叠的）旧锚点
      final segs = <(int, int)>[];
      var pos = 0;
      for (var i = 0, n = 1 + rnd.nextInt(6); i < n; i++) {
        final len = 1 + rnd.nextInt(8);
        segs.add((pos, pos + len));
        pos += len;
      }
      final ids = [
        for (var j = 0, n = rnd.nextInt(6); j < n; j++)
          () {
            final s = rnd.nextInt(pos);
            return a('e$j', s, s + 1 + rnd.nextInt(pos - s));
          }(),
      ];
      final m = matchIdentities(ids, segs);
      final shuffled = matchIdentities([...ids]..shuffle(rnd), segs);
      expect(shuffled.keyOfSegment, m.keyOfSegment, reason: 'round $round');
      expect(shuffled.retired, m.retired);
      expect(shuffled.ambiguous, m.ambiguous);
      final usedKeys = m.keyOfSegment.whereType<String>().toList();
      expect(usedKeys.toSet(), hasLength(usedKeys.length));
      expect({...usedKeys, ...m.retired}, {for (final i in ids) i.key});
      for (var i = 0; i < segs.length; i++) {
        final k = m.keyOfSegment[i];
        if (k == null) continue;
        final id = ids.firstWhere((x) => x.key == k);
        final (s, e) = segs[i];
        final ov = min(id.end, e) - max(id.start, s);
        expect(ov * 2 >= id.end - id.start && ov * 2 >= e - s, isTrue, reason: 'round $round seg $i');
      }
    }
  });
}
