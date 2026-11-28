// S3 时间阶段：点号写法在原文里其实是数字时不当钟点（08 #23）。
import 'package:test/test.dart';
import 'package:timezone/data/latest.dart' as tzdata;
import 'package:zizhuan_core/legacy/extraction/src/pipeline/time_stage.dart';

Map _times(String seg, List<String> surfaces) => computeTimes({
      'segments': [{'text': seg}],
      'events': [
        {
          'segment': 0,
          'tense': 'past',
          'time_mentions': [for (final x in surfaces) {'surface': x, 'occurrence': 1, 'role': 'when', 'target': 'event'}],
        }
      ],
    }, inputUtcMs: DateTime.parse('2026-11-12T22:40:00+08:00').millisecondsSinceEpoch, tzName: 'Asia/Shanghai', dayBoundaryMin: 240);

void main() {
  setUpAll(tzdata.initializeTimeZones);

  test('原文里的"晚上 8.10"是钟点', () {
    final ev = (_times('我们到那儿已经晚上 8.10 了', ['晚上 8.10'])['events'] as List).single as Map;
    expect(ev['occurs_precision'], 'minute');
    expect(ev['occurs_start_utc_ms'], DateTime.parse('2026-11-12T20:10:00+08:00').millisecondsSinceEpoch);
  });

  test('原文里的"2.50 元"不是钟点：发生时间退回记录日，提及标 unresolved', () {
    final ev = (_times('买了 2.50 元的水', ['2.50'])['events'] as List).single as Map;
    expect(ev['occurs_precision'], 'unknown');
    expect(ev['occurrence_date'], '2026-11-12');
    final m = (ev['mentions'] as List).single as Map;
    expect(m['status'], 'unresolved');
  });
}
