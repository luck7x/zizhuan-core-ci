// 逻辑日窗口（[日界线, 次日日界线)，UTC 毫秒）：大事按周统计用（domain/weeks.dart）。
import '../../../base/src/logical_day.dart' show wallToUtcMs;

({int start, int end}) logicalDayWindow(String date, {required int boundaryMin, required String tz}) {
  final parts = date.split('-').map(int.parse).toList();
  if (parts.length != 3) throw FormatException('日期应为 YYYY-MM-DD', date);
  final hour = boundaryMin ~/ 60;
  final minute = boundaryMin % 60;
  // 本地构造负责日历日期规整；time_rules 使用 UTC DateTime 承载墙钟字段。
  final startLocal = DateTime(parts[0], parts[1], parts[2], hour, minute);
  final endLocal = DateTime(parts[0], parts[1], parts[2] + 1, hour, minute);
  DateTime wall(DateTime d) => DateTime.utc(d.year, d.month, d.day, d.hour, d.minute);
  return (start: wallToUtcMs(tz, wall(startLocal)), end: wallToUtcMs(tz, wall(endLocal)));
}
