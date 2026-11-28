/// 人工绝对时间的共用值校验；无效返回 null，命令与 AI 方案使用同一口径。
Map<String, Object?>? eventTimeValue(
  ({String date, String precision, int? startMin, int? endMin}) time,
) {
  final date = DateTime.tryParse('${time.date}T00:00:00Z');
  if (!RegExp(r'^\d{4}-\d{2}-\d{2}$').hasMatch(time.date) ||
      date == null ||
      date.year < 1 ||
      date.toIso8601String().substring(0, 10) != time.date ||
      !const {
        'minute',
        'hour',
        'part_of_day',
        'day',
        'week',
        'month',
        'year',
      }.contains(time.precision)) {
    return null;
  }
  if (!const {'minute', 'hour', 'part_of_day'}.contains(time.precision)) {
    return time.startMin != null || time.endMin != null
        ? null
        : {'date': time.date, 'precision': time.precision};
  }
  final start = time.startMin;
  if (start == null || start < 0 || start >= 1440) return null;
  final end =
      time.endMin ??
      (time.precision == 'part_of_day'
          ? null
          : start + (time.precision == 'hour' ? 60 : 1));
  if (end == null ||
      end <= start ||
      (time.precision == 'hour' && end != start + 60)) {
    return null;
  }
  return {
    'date': time.date,
    'precision': time.precision,
    'start_min': start,
    'end_min': end,
  };
}
