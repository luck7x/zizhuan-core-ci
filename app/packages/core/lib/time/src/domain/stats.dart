// 时间块分类累计、已记录并集与空白统计（方案 §6.2）。
class DayStats {
  const DayStats({required this.byCategory, required this.recorded, required this.blank});
  final Map<String?, double> byCategory;
  final double recorded, blank;
}

DayStats dayStats(List<({String? categoryId, double start, double end})> clipped, double dayMinutes) {
  final byCategory = <String?, double>{};
  final intervals = <(double, double)>[];
  for (final block in clipped) {
    final duration = block.end - block.start;
    byCategory.update(block.categoryId, (current) => current + duration, ifAbsent: () => duration);
    if (block.end > block.start) intervals.add((block.start, block.end));
  }
  intervals.sort((a, b) => a.$1.compareTo(b.$1));
  var recorded = 0.0;
  if (intervals.isNotEmpty) {
    var start = intervals.first.$1;
    var end = intervals.first.$2;
    for (final interval in intervals.skip(1)) {
      if (interval.$1 <= end) {
        if (interval.$2 > end) end = interval.$2;
      } else {
        recorded += end - start;
        start = interval.$1;
        end = interval.$2;
      }
    }
    recorded += end - start;
  }
  return DayStats(byCategory: byCategory, recorded: recorded, blank: dayMinutes - recorded);
}
