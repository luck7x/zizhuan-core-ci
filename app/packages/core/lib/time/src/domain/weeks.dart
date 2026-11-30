// 自然周与每周时长（docs/milestones-plan.md §5）：周从周一的日界线起，半开区间 [周一 日界线, 下周一 日界线)；
// 块按与周窗口的交集计入（跨周、跨午夜不重复），并行块各自相加。
import 'day_window.dart';

String _ymd(DateTime d) => '${d.year.toString().padLeft(4, '0')}-${d.month.toString().padLeft(2, '0')}-${d.day.toString().padLeft(2, '0')}';

/// [today] 所在自然周往前共 [weeks] 周的窗口，旧的在前、本周最后。[monday] 是这周周一的逻辑日。
List<({String monday, int start, int end})> weekWindows(String today, {required int weeks, required int boundaryMin, required String tz}) {
  final t = DateTime.parse('${today}T00:00:00Z');
  final monday = DateTime.utc(t.year, t.month, t.day - (t.weekday - 1));
  return [
    for (var i = weeks - 1; i >= 0; i--)
      (
        monday: _ymd(DateTime.utc(monday.year, monday.month, monday.day - 7 * i)),
        start: logicalDayWindow(_ymd(DateTime.utc(monday.year, monday.month, monday.day - 7 * i)), boundaryMin: boundaryMin, tz: tz).start,
        end: logicalDayWindow(_ymd(DateTime.utc(monday.year, monday.month, monday.day - 7 * i + 7)), boundaryMin: boundaryMin, tz: tz).start,
      ),
  ];
}

/// 每个窗口里块的时长（毫秒）。
List<int> weeklyMs(Iterable<({int start, int end})> blocks, List<({String monday, int start, int end})> windows) => [
      for (final w in windows)
        blocks.fold<int>(0, (sum, b) {
          final a = b.start > w.start ? b.start : w.start, z = b.end < w.end ? b.end : w.end;
          return z > a ? sum + z - a : sum;
        }),
    ];
