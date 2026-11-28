import 'package:test/test.dart';
import 'package:zizhuan_core/base/src/clock.dart';
import 'package:zizhuan_core/base/src/ids.dart';

void main() {
  test('FakeClock 只在 advance 时前进', () {
    final c = FakeClock(1000);
    expect(c.nowUtcMs(), 1000);
    c.advance(const Duration(seconds: 61));
    expect(c.nowUtcMs(), 62000);
  });
  test('uuidV7：格式正确、版本位是 7、时间戳部分（前 48 位）不回退', () {
    final ids = [for (var i = 0; i < 200; i++) uuidV7()];
    expect(ids.toSet(), hasLength(200));
    for (final id in ids) {
      expect(id, matches(RegExp(r'^[0-9a-f]{8}-[0-9a-f]{4}-7[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$')));
    }
    final ts = [for (final id in ids) id.replaceAll('-', '').substring(0, 12)]; // 同一毫秒内的先后由随机位决定，不保证
    expect([...ts]..sort(), ts);
  });
  test('sequentialIds', () {
    final g = sequentialIds('c');
    expect([g(), g()], ['c1', 'c2']);
  });
}
