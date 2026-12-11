// 逻辑日窗口测试（方案 §2.2）：大事按周统计用。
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
}
