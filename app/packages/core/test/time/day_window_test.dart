// 逻辑日窗口、裁切与跨日标注测试（方案 §2.2）。
import 'package:test/test.dart';
import 'package:timezone/data/latest.dart' as tzdata;
import 'package:zizhuan_core/base/src/logical_day.dart' show wallToUtcMs;
import 'package:zizhuan_core/time/src/domain/day_window.dart';

const _tz = 'Asia/Shanghai';
int _ms(int y, int m, int d, int h, [int minute = 0]) => wallToUtcMs(_tz, DateTime.utc(y, m, d, h, minute));

void main() {
  setUpAll(tzdata.initializeTimeZones);

  test('日界线 0、2、4 点生成半开 UTC 窗口', () {
    for (final boundary in [0, 120, 240]) {
      final window = logicalDayWindow('2026-11-25', boundaryMin: boundary, tz: _tz);
      expect(window.start, _ms(2026, 11, 25, boundary ~/ 60, boundary % 60));
      expect(window.end, _ms(2026, 11, 26, boundary ~/ 60, boundary % 60));
    }
  });

  test('裁切返回相对窗口分钟，端点相接不相交', () {
    final window = (start: _ms(2026, 11, 25, 4), end: _ms(2026, 11, 25, 6));
    expect(clipToWindow(_ms(2026, 11, 25, 3), _ms(2026, 11, 25, 5), window), (start: 0.0, end: 60.0));
    expect(clipToWindow(_ms(2026, 11, 25, 4), _ms(2026, 11, 25, 6), window), (start: 0.0, end: 120.0));
    expect(clipToWindow(_ms(2026, 11, 25, 2), _ms(2026, 11, 25, 4), window), isNull);
    expect(clipToWindow(_ms(2026, 11, 25, 6), _ms(2026, 11, 25, 7), window), isNull);

    final boundaryWindow = (start: _ms(2026, 11, 25, 4), end: _ms(2026, 11, 26, 4));
    expect(
      clipToWindow(wallToUtcMs(_tz, DateTime.utc(2026, 11, 25, 3, 57)), wallToUtcMs(_tz, DateTime.utc(2026, 11, 25, 4, 3)), boundaryWindow),
      (start: 0.0, end: 3.0),
    );
  });

  test('时间标签只在跨日端标日期，并压缩连续相同日期', () {
    expect(blockTimeText(_ms(2026, 11, 26, 1), _ms(2026, 11, 26, 2), '2026-11-25', _tz), '11/26 1:00–2:00');
    final overnightStart = _ms(2026, 11, 25, 3, 30);
    final overnightEnd = _ms(2026, 11, 25, 4, 30);
    expect(blockTimeText(overnightStart, overnightEnd, '2026-11-24', _tz), '11/25 3:30–4:30');
    expect(blockTimeText(overnightStart, overnightEnd, '2026-11-25', _tz), '3:30–4:30');
    expect(blockTimeText(overnightStart, overnightEnd, '2026-11-24', _tz, startOnly: true), '11/25 3:30');
  });
}
