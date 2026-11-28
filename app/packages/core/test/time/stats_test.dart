// 分类时长、区间并集及空白统计测试（方案 §6.2、§8）。
import 'package:test/test.dart';
import 'package:zizhuan_core/time/src/domain/stats.dart';

void main() {
  test('并行块按分类分别累计，但 recorded 只计时间并集', () {
    final stats = dayStats([
      (categoryId: 'work', start: 540, end: 660),
      (categoryId: 'work', start: 600, end: 720),
    ], 1440);
    expect(stats.byCategory['work'], 240);
    expect(stats.recorded, 180);
    expect(stats.blank, 1260);
  });

  test('未分类保留 null key，空列表全为空白', () {
    final uncategorized = dayStats([(categoryId: null, start: 10, end: 25)], 60);
    expect(uncategorized.byCategory[null], 15);
    expect(uncategorized.recorded, 15);
    expect(uncategorized.blank, 45);

    final empty = dayStats([], 1440);
    expect(empty.byCategory, isEmpty);
    expect(empty.recorded, 0);
    expect(empty.blank, 1440);
  });
}
