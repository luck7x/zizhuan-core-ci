// S3 时间（08）：把抽取结果里的时间表达式解析成确定的结果，作为 run 的一个阶段输出保存。
// 投影重建只读这份输出，不再调用时间规则——规则升级后，旧轮次重建出来的结果不变（I-2）。
import '../../../../base/src/text/spans.dart';
import '../../../../base/src/logical_day.dart';
import '../../../../base/src/time_rules.dart';

String _date(DateTime d) => d.toIso8601String().substring(0, 10);
String _iso(DateTime d) => d.toIso8601String().substring(0, 19);
String _precision(Precision p) => p == Precision.partOfDay ? 'part_of_day' : p.name;
const _policy = {AnchorPolicy.recordDate: 'record_date', AnchorPolicy.inputInstant: 'input_instant', AnchorPolicy.absolute: 'absolute'};

/// [payload] 是 S2 清理后的抽取结果。返回每个事件的发生时间与每个时间表达式的解析结果（含指向大事的，供 S-F 使用）。
Map computeTimes(Map payload, {required int inputUtcMs, required String tzName, required int dayBoundaryMin}) {
  final segs = [for (final x in payload['segments'] as List) (x as Map)['text'] as String];
  final inputWall = utcMsToWall(tzName, inputUtcMs);
  return {
    'rules_version': timeRulesVersion,
    'events': [
      for (final ev in (payload['events'] as List).cast<Map>())
        () {
          final ctx = TimeContext(inputWall, tzName: tzName, boundaryMin: dayBoundaryMin, tense: Tense.values.byName(ev['tense'] as String));
          final tms = (ev['time_mentions'] as List).cast<Map>(), seg = segs[ev['segment'] as int];
          bool number(Map t) => switch (locateNth(seg, t['surface'] as String, t['occurrence'] as int)) {
                (final a, final b) => dotNumberInContext(t['surface'] as String, seg.substring(0, a), seg.substring(b)),
                null => false,
              };
          // 事件的发生时间：只看指向这件事本身、且不是截止时间的表达式（08 §5.1）；原文里其实是数字的点号写法不算（#23）
          final own = [for (final t in tms) if (t['target'] == 'event' && t['role'] != 'deadline' && !number(t)) t['surface'] as String];
          final r = own.isEmpty ? null : resolveEvent(own, ctx);
          final usable = r != null && r.status != Status.unresolved && r.span != null;
          final occ = r == null ? ctx.recordDate : occurrenceDate(r, ctx);
          return {
            'segment': ev['segment'],
            'occurs_start_utc_ms': usable ? wallToUtcMs(tzName, r.span!.start) : null,
            'occurs_end_utc_ms': usable ? wallToUtcMs(tzName, r.span!.end) : null,
            'occurs_precision': usable ? _precision(r.precision!) : 'unknown',
            'occurs_status': r == null ? 'none' : r.status.name,
            'occurs_source': usable ? 'rule' : 'default_input',
            'occurrence_date': occ == null ? null : _date(occ),
            'planned_for_date': usable && ev['tense'] == 'planned' && r.status == Status.resolved ? _date(r.span!.start) : null,
            'mentions': [
              for (final t in tms)
                if (locateNth(seg, t['surface'] as String, t['occurrence'] as int) case final at?)
                  () {
                    final tr = number(t) ? const TimeResult(Status.unresolved, [], reason: '原文里是数字，不是钟点') : resolveTime(t['surface'] as String, ctx),
                        sp = tr.span;
                    final has = tr.status != Status.unresolved && sp != null;
                    return {
                      'surface': t['surface'], 'occurrence': t['occurrence'], 'role': t['role'], 'target': t['target'],
                      'at': [at.$1, at.$2], // 段内位置
                      'status': tr.status.name,
                      'anchor_policy': _policy[tr.anchor] ?? 'record_date',
                      'anchor_date': tr.anchor == AnchorPolicy.recordDate ? _date(ctx.recordDate) : null,
                      'local_start': has ? _iso(sp.start) : null, 'local_end': has ? _iso(sp.end) : null,
                      'start_utc_ms': has ? wallToUtcMs(tzName, sp.start) : null, 'end_utc_ms': has ? wallToUtcMs(tzName, sp.end) : null,
                      'precision': has && tr.precision != null ? _precision(tr.precision!) : null,
                      'candidates': tr.status == Status.ambiguous ? [for (final x in tr.candidates) [_iso(x.start), _iso(x.end)]] : null,
                      'reason': tr.reason.isEmpty ? null : tr.reason,
                    };
                  }(),
            ],
          };
        }(),
    ],
  };
}
