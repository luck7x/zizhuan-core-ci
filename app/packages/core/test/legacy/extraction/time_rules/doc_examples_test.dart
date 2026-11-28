// docs/08 正文里写明的例子（不依赖 fixtures）。
import 'package:test/test.dart';
import 'package:timezone/data/latest.dart' as tzdata;
import 'package:zizhuan_core/base/src/logical_day.dart';
import 'package:zizhuan_core/legacy/extraction/src/domain/time_rules.dart';

String s(TimeResult r) => '${r.status.name} ${r.candidates.join(' | ')} ${r.precision?.name}';
TimeContext at(String iso, [Tense t = Tense.unknown, int boundary = 240]) {
  final p = DateTime.parse('${iso}Z');
  return TimeContext(p, tense: t, boundaryMin: boundary);
}

void main() {
  setUpAll(tzdata.initializeTimeZones);

  test('§2 日界线：03:59 与 04:00 两侧', () {
    expect(at('2026-11-13T03:59').recordDate, wall(2026, 11, 12));
    expect(at('2026-11-13T04:00').recordDate, wall(2026, 11, 13));
    expect(at('2026-11-13T00:40', Tense.unknown, 0).recordDate, wall(2026, 11, 13));
  });

  test('§3 例：00:40 写"今天/明早/刚才"', () {
    final c = at('2026-11-13T00:40', Tense.past);
    expect(s(resolveTime('今天', c)), 'resolved [2026-11-12T00:00, 2026-11-13T00:00) day');
    expect(s(resolveTime('明早', at('2026-11-13T00:40', Tense.planned))), 'resolved [2026-11-13T06:00, 2026-11-13T09:00) partOfDay');
    expect(s(resolveTime('刚才', c)), 'resolved [2026-11-12T23:40, 2026-11-13T00:40) hour');
  });

  test('§2.1 凌晨表', () {
    final day = at('2026-11-12T10:00', Tense.past);
    final r = resolveTime('今天凌晨三点', day);
    expect(s(r), 'resolved [2026-11-12T03:00, 2026-11-12T03:01) minute');
    expect(occurrenceDate(r, day), wall(2026, 11, 11)); // 熬夜属于前一天
    final night = at('2026-11-13T00:40', Tense.planned);
    expect(s(resolveTime('今天凌晨一点', night)), 'resolved [2026-11-13T01:00, 2026-11-13T01:01) minute');
    expect(s(resolveTime('昨天凌晨', at('2026-11-13T00:40', Tense.past))), 'resolved [2026-11-12T00:00, 2026-11-12T06:00) partOfDay');
    expect(s(resolveTime('明天凌晨', night)),
        'ambiguous [2026-11-13T00:00, 2026-11-13T06:00) | [2026-11-14T00:00, 2026-11-14T06:00) partOfDay');
    expect(s(resolveTime('今晚', night)), 'resolved [2026-11-12T18:00, 2026-11-12T23:00) partOfDay');
  });

  test('§2.2 day 精度不再减日界线', () {
    final c = at('2026-11-13T00:40', Tense.past);
    expect(occurrenceDate(resolveTime('今天', c), c), wall(2026, 11, 12));
  });

  test('#26 例：11/15 08:40 写"昨晚十一点到凌晨一点"', () {
    expect(s(resolveTime('昨晚十一点到凌晨一点', at('2026-11-15T08:40', Tense.past))),
        'resolved [2026-11-14T23:00, 2026-11-15T01:00) minute');
  });

  test('#26 日期范围进位、裸钟点范围不默认下午', () {
    expect(s(resolveTime('11月30日到2日', at('2026-11-20T10:00', Tense.planned))),
        'resolved [2026-11-30T00:00, 2026-12-03T00:00) day');
    final r = resolveTime('3点到5点', at('2026-11-14T10:00', Tense.planned));
    expect(r.status, Status.ambiguous);
    expect(r.candidates, hasLength(2));
  });

  test('#24 矛盾、#31 模糊数、#32 无法确定', () {
    final c = at('2026-11-14T10:00', Tense.past);
    for (final e in ['凌晨八点', '下午十点', '二十几号', '过几天', '吃完饭后', '十几分钟前']) {
      expect(resolveTime(e, c).status, Status.unresolved, reason: e);
    }
  });

  test('#23 点号钟点：同冒号写法；数字、版本号、像记录日的"月.日"不算', () {
    final night = at('2026-11-12T22:40', Tense.past), morning = at('2026-11-12T10:00', Tense.past);
    expect(s(resolveTime('晚上8.10', night)), 'resolved [2026-11-12T20:10, 2026-11-12T20:11) minute');
    expect(s(resolveTime('大早上 8.30', morning)), 'resolved [2026-11-12T08:30, 2026-11-12T08:31) minute');
    expect(s(resolveTime('08.30', morning)), 'resolved [2026-11-12T08:30, 2026-11-12T08:31) minute');
    final bare = resolveTime('8.30', morning); // 裸钟点同 #22：两个候选，首选不晚于 T 的最近者
    expect(bare.status, Status.ambiguous);
    expect(bare.span, Span(wall(2026, 11, 12, 8, 30), wall(2026, 11, 12, 8, 31)));
    final approx = resolveTime('5.30 左右', at('2026-11-12T23:00', Tense.past));
    expect(approx.span, Span(wall(2026, 11, 12, 17), wall(2026, 11, 12, 18)));
    expect(s(resolveTime('晚上8.10到9.30', night)), 'resolved [2026-11-12T20:10, 2026-11-12T21:30) minute');
    for (final e in ['2.50元', 'v1.20', '12.5%', '1.30.0']) {
      expect(resolveTime(e, night).status, Status.unresolved, reason: e);
    }
    expect(resolveTime('11.20', at('2026-11-20T10:00', Tense.past)).status, Status.unresolved);
    expect(resolveTime('11.20', at('2026-11-21T22:00', Tense.past)).status, Status.ambiguous);
    expect(dotNumberInContext('2.50', '买了 ', ' 元的水'), isTrue);
    expect(dotNumberInContext('10.25', '跑了 ', 'km'), isTrue);
    expect(dotNumberInContext('1.20', '升级到 v', ''), isTrue);
    expect(dotNumberInContext('8.30', '大早上 ', ' 到医院'), isFalse);
    expect(dotNumberInContext('8点', '买了 ', ' 元'), isFalse); // 不是点号写法不管
  });

  test('§5.3 夏令时：跳过与重复', () {
    // 2026-03-08 02:00 纽约跳到 03:00；2026-11-01 01:00–02:00 重复
    final gap = resolveTime('凌晨两点半', TimeContext(DateTime.utc(2026, 3, 8, 10), tzName: 'America/New_York', tense: Tense.past));
    expect(s(gap), 'ambiguous [2026-03-08T03:00, 2026-03-08T03:01) minute');
    final dup = resolveTime('凌晨一点半', TimeContext(DateTime.utc(2026, 11, 1, 10), tzName: 'America/New_York', tense: Tense.past));
    expect(s(dup), 'ambiguous [2026-11-01T01:30, 2026-11-01T01:31) minute');
    final rel = resolveTime('两小时前', TimeContext(DateTime.utc(2026, 3, 8, 3, 30), tzName: 'America/New_York', tense: Tense.past));
    expect(rel.span!.start.hour * 60 + rel.span!.start.minute, 0 * 60 + 18); // 绝对时间减 2.2 小时 = 00:18 EST，不是墙上 01:18
  });
}
