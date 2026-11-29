// 一天任务的到期算法（纯函数）：最后一次改动之后等满 [delayMs]，或改动之后经过了某个检查点。等待时长与检查点由各任务给出。
// 由原 day/src/day_summary_jobs.dart 拆出（docs/thoughts-plan.md §1），算法不变。
import 'logical_day.dart';

/// 这一天在 [tzName] 墙上时间的各个整点检查点（UTC 毫秒）。
List<int> wallCheckpoints(String date, String tzName, List<int> hours) {
  final d = DateTime.parse('${date}T00:00:00Z');
  return [for (final h in hours) wallToUtcMs(tzName, wall(d.year, d.month, d.day, h))];
}

/// 到期：距最后一次改动已满 [delayMs]，或改动之后经过了某个检查点。
bool dueAfterChange(int lastChangedMs, int nowMs, {required int delayMs, required List<int> checkpointsMs}) =>
    nowMs - lastChangedMs >= delayMs || checkpointsMs.any((c) => lastChangedMs < c && c <= nowMs);
