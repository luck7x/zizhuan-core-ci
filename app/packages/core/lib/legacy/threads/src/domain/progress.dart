// 02 §5.5、06 §7：纯规则；时钟、发生归属日和状态历史由调用方注入。
import '../../../../base/src/clock.dart';

class ThreadProgress {
  const ThreadProgress(this.cardId, this.eventKey, this.utcMs, this.day);
  final String cardId, eventKey, day;
  final int utcMs;
}

int? effectiveProgressTime({required String state, required String kind, required String tense,
    required String occursStatus, int? occursStartUtcMs, required int inputUtcMs, required Clock clock}) {
  if (state != 'linked' || kind != 'progress' || !const {'past', 'ongoing'}.contains(tense)) return null;
  final at = occursStatus == 'resolved' ? occursStartUtcMs : inputUtcMs;
  return at != null && at <= clock.nowUtcMs() ? at : null;
}

/// 同卡取最后一次有效进展；统计间隔时再按发生归属日去重。
List<ThreadProgress> cardProgress(Iterable<ThreadProgress> events) {
  final cards = <String, ThreadProgress>{};
  for (final p in events) {
    if (!cards.containsKey(p.cardId) || cards[p.cardId]!.utcMs < p.utcMs) cards[p.cardId] = p;
  }
  return cards.values.toList()..sort((a, b) => a.utcMs.compareTo(b.utcMs));
}

List<int> progressIntervals(Iterable<ThreadProgress> progress) {
  final days = cardProgress(progress).map((p) => p.day).toSet().toList()..sort();
  final from = days.length > 9 ? days.length - 9 : 0;
  return [for (var i = from + 1; i < days.length; i++)
    DateTime.parse('${days[i]}T00:00:00Z').difference(DateTime.parse('${days[i - 1]}T00:00:00Z')).inDays];
}

double? medianInterval(Iterable<ThreadProgress> progress) {
  final samples = progressIntervals(progress)..sort();
  if (samples.isEmpty) return null;
  final middle = samples.length ~/ 2;
  return samples.length.isOdd ? samples[middle].toDouble() : (samples[middle - 1] + samples[middle]) / 2;
}

double staleAfterDays(Iterable<ThreadProgress> progress) {
  if (progressIntervals(progress).length < 4) return 14;
  return (3 * medianInterval(progress)!).clamp(14, 90).toDouble();
}

/// 手动恢复 active 的生效时间也是 stale 起点；回填早于当前状态的进展只更新统计。
String evaluateThreadState({required String status, required int effectiveUtcMs, required int createdUtcMs,
    int? userActiveUtcMs, required List<ThreadProgress> progress, required Clock clock}) {
  if (status == 'ended') return status;
  final points = cardProgress(progress), latest = points.isEmpty ? null : points.last.utcMs;
  if (const {'no_followup', 'paused'}.contains(status)) {
    if (latest == null || latest <= effectiveUtcMs) return status;
    status = 'active';
  }
  var anchor = latest ?? createdUtcMs;
  if (userActiveUtcMs != null && userActiveUtcMs > anchor) anchor = userActiveUtcMs;
  return clock.nowUtcMs() - anchor > staleAfterDays(points) * const Duration(days: 1).inMilliseconds ? 'no_followup' : 'active';
}
