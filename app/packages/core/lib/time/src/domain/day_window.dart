// 逻辑日窗口、裁切与时间标签（方案 §2.2）。
import '../../../base/src/logical_day.dart' show utcMsToWall, wallToUtcMs;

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

/// 休息最长 12 小时：只有开始在日界线前 12 小时以内的休息才挪动分界。
const restLookbackMs = 12 * 3600000;

/// 跨过日界线的休息（入睡；2026-12-10 用户定）：新的一天从入睡那一刻开始，前一天到那一刻为止；没有就还是日界线。
/// 只用于时间页的日视图；卡片归哪天不受影响。[rests]：休息块的起止（UTC 毫秒）。
({int start, int end}) restShiftedWindow(({int start, int end}) w, Iterable<({int start, int end})> rests) {
  int edge(int e) {
    var x = e;
    for (final r in rests) {
      if (r.start < x && r.end > e && e - r.start <= restLookbackMs) x = r.start;
    }
    return x;
  }

  return (start: edge(w.start), end: edge(w.end));
}

({double start, double end})? clipToWindow(
  int startUtcMs,
  int endUtcMs,
  ({int start, int end}) w,
) {
  final start = startUtcMs > w.start ? startUtcMs : w.start;
  final end = endUtcMs < w.end ? endUtcMs : w.end;
  if (end <= start) return null;
  const minuteMs = 60000.0;
  return (start: (start - w.start) / minuteMs, end: (end - w.start) / minuteMs);
}

String blockTimeText(int startUtcMs, int endUtcMs, String date, String tz, {bool startOnly = false}) {
  final start = utcMsToWall(tz, startUtcMs);
  final end = utcMsToWall(tz, endUtcMs);
  final pageDate = date.split('-').map(int.parse).toList();
  bool sameDay(DateTime a, DateTime b) => a.year == b.year && a.month == b.month && a.day == b.day;
  String time(DateTime t) => '${t.hour}:${t.minute.toString().padLeft(2, '0')}';
  String prefix(DateTime t) => '${t.month}/${t.day} ';
  final startText = '${sameDay(start, DateTime.utc(pageDate[0], pageDate[1], pageDate[2])) ? '' : prefix(start)}${time(start)}';
  if (startOnly) return startText;
  final endDiffersFromPage = !sameDay(end, DateTime.utc(pageDate[0], pageDate[1], pageDate[2]));
  final endText = '${endDiffersFromPage && !sameDay(start, end) ? prefix(end) : ''}${time(end)}';
  return '$startText–$endText';
}
