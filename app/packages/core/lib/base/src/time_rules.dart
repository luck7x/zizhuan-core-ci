// 时间规则 time-rules-1：中文时间表达式 → 本地区间、精度、状态。权威定义见 docs/08-时间规则.md。
// 2026-11-29 从 legacy/extraction/src/domain 原样搬到 base（docs/day-layer-plan.md D2）：逐卡识别与全天整理共用；算法与 timeRulesVersion 不变。
// 约定：本地墙上时间一律用 DateTime.utc(...) 承载（只当"年月日时分"容器，不代表 UTC），避免宿主机时区干扰；
// 真正的时区只在两处用到：相对时刻的加减（夏令时日不是 24 小时）和本地时刻存在性检查（§5.3）。
import 'package:timezone/timezone.dart' as tz;

import 'logical_day.dart';

enum Tense { past, planned, ongoing, unknown }

enum Precision { minute, hour, partOfDay, day, week, month, year }

enum Status { resolved, ambiguous, unresolved }

enum AnchorPolicy { recordDate, inputInstant, absolute }

enum Role { when, deadline, duration }

DateTime _at(DateTime d, int hour, [int minute = 0]) => wall(d.year, d.month, d.day, hour, minute); // hour ≥ 24 自动进到次日

const _min1 = Duration(minutes: 1);

class Span {
  final DateTime start;
  final DateTime end; // 左闭右开；钟点时刻为 [t, t+1 分钟)
  const Span(this.start, this.end);
  @override
  String toString() => '[${_fmt(start)}, ${_fmt(end)})';
  @override
  bool operator ==(Object other) => other is Span && other.start == start && other.end == end;
  @override
  int get hashCode => Object.hash(start, end);
}

String _fmt(DateTime t) => t.toIso8601String().substring(0, 16);

class TimeContext {
  final DateTime input; // 卡片输入的本地时刻
  final String tzName;
  final int boundaryMin; // 日界线，默认 04:00 = 240
  final Tense tense;
  const TimeContext(this.input, {this.tzName = 'Asia/Shanghai', this.boundaryMin = 240, this.tense = Tense.unknown});
  DateTime get recordDate => logicalDate(input, boundaryMin);
  DateTime get inputDay => dayOf(input);
}

class TimeResult {
  final Status status;
  final List<Span> candidates; // resolved：1 个；ambiguous：首选在前；unresolved：可能保留范围的另一端
  final Precision? precision;
  final AnchorPolicy? anchor;
  final Role role;
  final Duration? duration;
  final String reason; // unresolved / ambiguous 的原因（调试与界面提示）
  final bool isRange; // §5.1 合成：范围优先于单点
  const TimeResult(this.status, this.candidates,
      {this.precision, this.anchor, this.role = Role.when, this.duration, this.reason = '', this.isRange = false});
  Span? get span => candidates.isEmpty ? null : candidates.first;
  @override
  String toString() => '${status.name} $candidates ${precision?.name} ${anchor?.name} ${role.name}'
      '${duration == null ? '' : ' dur=${duration!.inMinutes}m'}${reason.isEmpty ? '' : ' ($reason)'}';
}

TimeResult _unresolved(String reason, [List<Span> keep = const []]) =>
    TimeResult(Status.unresolved, keep, reason: reason);

class _Unresolved implements Exception {
  final String reason;
  _Unresolved(this.reason);
}

// ───────────── 数字（#31） ─────────────

const _cnDigit = {'零': 0, '〇': 0, '一': 1, '二': 2, '两': 2, '三': 3, '四': 4, '五': 5, '六': 6, '七': 7, '八': 8, '九': 9};

int _num(String s) {
  if (RegExp(r'^\d+$').hasMatch(s)) return int.parse(s);
  if (s.contains('几')) throw _Unresolved('模糊数：$s');
  final i = s.indexOf('十');
  if (i < 0) {
    var v = 0; // 单个汉字，或逐位写法（二〇二六、零五）
    for (final c in s.split('')) {
      final d = _cnDigit[c] ?? (throw _Unresolved('不是数字：$s'));
      v = v * 10 + d;
    }
    return v;
  }
  final tens = i == 0 ? 1 : _cnDigit[s.substring(0, i)];
  final ones = i == s.length - 1 ? 0 : _cnDigit[s.substring(i + 1)];
  if (tens == null || ones == null || i > 1 || s.length - i > 2) throw _Unresolved('不是数字：$s');
  return tens * 10 + ones;
}

// ───────────── 解析（§4 AST 的最小子集） ─────────────

sealed class _Date {}

class _RelDay extends _Date {
  final int offset;
  _RelDay(this.offset);
}

class _Weekday extends _Date {
  final int weekday; // 1=周一 … 7=周日
  final int? weekOffset; // null = 按时态取最近
  _Weekday(this.weekday, this.weekOffset);
}

class _Weekend extends _Date {
  final int? weekOffset;
  _Weekend(this.weekOffset);
}

class _RelWeek extends _Date {
  final int offset;
  _RelWeek(this.offset);
}

class _RelMonth extends _Date {
  final int offset;
  final String? part; // 初 / 中 / 底
  _RelMonth(this.offset, this.part);
}

class _RelYear extends _Date {
  final int offset;
  final String? part;
  _RelYear(this.offset, this.part);
}

class _Abs extends _Date {
  final int? year, month, day; // day == null：只有月份（月份范围用）
  _Abs(this.year, this.month, this.day);
}

class _Clock {
  final int hour, minute;
  final bool explicit; // 24 小时制写法（15:20、十五点、0 点、24:00、补零的 09:30）→ 唯一
  final bool dot; // 点号写法（8.30）
  _Clock(this.hour, this.minute, this.explicit, {this.dot = false});
}

class _Expr {
  final _Date? date;
  final String? part;
  final _Clock? clock;
  _Expr(this.date, this.part, this.clock);
}

const _n = '[0-9零〇一二两三四五六七八九十几]+';
final _reIso = RegExp(r'(\d{4})[-/.](\d{1,2})[-/.](\d{1,2})[日号]?');
final _reYmd = RegExp('(?:([0-9零〇一二三四五六七八九]{4})年)?($_n)月($_n)[日号]');
final _reSlash = RegExp(r'(\d{1,2})/(\d{1,2})');
final _reRelDay = RegExp('大前天|大后天|前天|后天|昨天|昨儿|今天|今儿|明天|明儿');
final _reRelDayPart = RegExp('(今|昨|明)(早|晚|夜)');
final _reWeekday = RegExp('(这|本|上|下)?个?(?:周|星期|礼拜)(末|[一二三四五六日天1-7])');
final _reRelWeek = RegExp('(这|本|上|下)个?(?:周|星期|礼拜)');
final _reRelMonth = RegExp('(这个月|本月|上个月|上月|下个月|下月)(初|中|底)?|月(初|中|底)');
final _reRelYear = RegExp('(今年|明年|去年|前年|后年)(初|中|底)?|年(初|中|底)');
final _reDayOnly = RegExp('($_n)[日号]');
final _reMonthOnly = RegExp('($_n)月份?');
final _rePart = RegExp('大?(凌晨|早上|早晨|清晨|上午|中午|下午|傍晚|晚上|夜里|深夜|半夜)'); // "大早上""大晚上"同时段
final _reClockColon = RegExp(r'(\d{1,2}):(\d{2})');
final _reClockDot = RegExp(r'(\d{1,2})\.(\d{2})(?![\d.])'); // #23 点号写法 8.30；"1.30.0""12.5"不算
final _reClockCn = RegExp('($_n)[点时](?:(半|一刻|三刻)|($_n)分?)?[钟整]?');

const _relDay = {'大前天': -3, '前天': -2, '昨天': -1, '昨儿': -1, '今天': 0, '今儿': 0, '明天': 1, '明儿': 1, '后天': 2, '大后天': 3};
const _rel3 = {'这': 0, '本': 0, '上': -1, '下': 1};
const _weekdayCh = {'一': 1, '二': 2, '三': 3, '四': 4, '五': 5, '六': 6, '日': 7, '天': 7, '1': 1, '2': 2, '3': 3, '4': 4, '5': 5, '6': 6, '7': 7};

_Expr _parseSingle(String s) {
  var pos = 0;
  Match? m;
  bool take(RegExp re) {
    m = re.matchAsPrefix(s, pos);
    if (m != null) pos = m!.end;
    return m != null;
  }

  String g(int i) => m!.group(i) ?? '';
  _Date? date;
  String? part;
  if (take(_reIso)) {
    date = _Abs(int.parse(g(1)), int.parse(g(2)), int.parse(g(3)));
  } else if (take(_reYmd)) {
    date = _Abs(g(1).isEmpty ? null : _num(g(1)), _num(g(2)), _num(g(3)));
  } else if (take(_reSlash)) {
    date = _Abs(null, int.parse(g(1)), int.parse(g(2)));
  } else if (take(_reRelDay)) {
    date = _RelDay(_relDay[g(0)]!);
  } else if (take(_reRelDayPart)) {
    date = _RelDay({'今': 0, '昨': -1, '明': 1}[g(1)]!);
    part = {'早': '早上', '晚': '晚上', '夜': '夜里'}[g(2)];
  } else if (take(_reWeekday)) {
    final off = g(1).isEmpty ? null : _rel3[g(1)];
    date = g(2) == '末' ? _Weekend(off) : _Weekday(_weekdayCh[g(2)]!, off);
  } else if (take(_reRelWeek)) {
    date = _RelWeek(_rel3[g(1)]!);
  } else if (take(_reRelMonth)) {
    final w = g(1);
    date = _RelMonth(w.isEmpty ? 0 : (w.startsWith('上') ? -1 : w.startsWith('下') ? 1 : 0), g(2).isEmpty ? (g(3).isEmpty ? null : g(3)) : g(2));
  } else if (take(_reRelYear)) {
    final w = g(1);
    date = _RelYear(w.isEmpty ? 0 : const {'今年': 0, '明年': 1, '去年': -1, '前年': -2, '后年': 2}[w]!, g(2).isEmpty ? (g(3).isEmpty ? null : g(3)) : g(2));
  } else if (take(_reDayOnly)) {
    date = _Abs(null, null, _num(g(1)));
  } else if (take(_reMonthOnly)) {
    date = _Abs(null, _num(g(1)), null);
  }
  if (part == null && take(_rePart)) part = g(1);
  _Clock? clock;
  if (take(_reClockColon) || take(_reClockDot)) {
    final h = int.parse(g(1));
    clock = _Clock(h, int.parse(g(2)), h > 12 || h == 0 || g(1).length == 2 && g(1).startsWith('0'), dot: s[m!.start + g(1).length] == '.');
  } else if (take(_reClockCn)) {
    final h = _num(g(1));
    final mi = switch (g(2)) { '半' => 30, '一刻' => 15, '三刻' => 45, _ => g(3).isEmpty ? 0 : _num(g(3)) };
    clock = _Clock(h, mi, h > 12 || h == 0);
  }
  if (pos != s.length || (date == null && part == null && clock == null)) throw _Unresolved('无法解析：$s');
  if (clock != null && (clock.hour > 24 || clock.minute > 59 || clock.hour == 24 && clock.minute > 0)) {
    throw _Unresolved('钟点越界：$s');
  }
  return _Expr(date, part, clock);
}

// ───────────── 求值 ─────────────

const _partHours = {
  '凌晨': (0, 6), '早上': (6, 9), '早晨': (6, 9), '清晨': (6, 9), '上午': (8, 12), '中午': (11, 13),
  '下午': (13, 18), '傍晚': (17, 19), '晚上': (18, 23), '夜里': (23, 27), '深夜': (23, 27), '半夜': (23, 27),
};

/// #24：时段 + 钟点 → 0–27 点（≥ 24 表示次日）；矛盾返回 null。
int? _hourWithPart(int h, String part) {
  bool inR(int a, int b) => h >= a && h <= b;
  return switch (part) {
    '凌晨' => h == 12 || h == 0 ? 0 : (inR(1, 6) ? h : null),
    '早上' || '早晨' || '清晨' => inR(4, 10) ? h : null,
    '上午' => inR(5, 12) ? h : null,
    '中午' => inR(11, 14) ? h : (inR(1, 2) ? h + 12 : null),
    '下午' => h == 12 || inR(13, 19) ? h : (inR(1, 7) ? h + 12 : null),
    '傍晚' => inR(16, 20) ? h : (inR(4, 8) ? h + 12 : null),
    '晚上' => inR(17, 23) ? h : (inR(5, 11) ? h + 12 : (h == 12 || h == 0 || h == 24 ? 24 : null)),
    '夜里' || '深夜' || '半夜' =>
      inR(21, 23) ? h : (inR(9, 11) ? h + 12 : (h == 12 || h == 0 || h == 24 ? 24 : (inR(1, 3) ? h + 24 : null))),
    _ => null,
  };
}

class _Days {
  final List<DateTime> days; // 日精度候选（日历日期）；1 个 = 唯一
  final Span? coarse; // 周/月/年/周末/月初… 这类区间
  final Precision precision;
  final AnchorPolicy anchor;
  final bool calendarRelative; // 来自"今天/昨天…"：凌晨按日历日锚定时需要偏移量
  final int relOffset;
  _Days(this.days, this.precision, this.anchor, {this.coarse, this.calendarRelative = false, this.relOffset = 0});
}

int _mod7(int x) => ((x % 7) + 7) % 7;
DateTime _monday(DateTime d) => plusDays(d, -(d.weekday - 1));
bool _valid(int y, int m, int d) => m >= 1 && m <= 12 && d >= 1 && wall(y, m, d).day == d;

_Days _resolveDate(_Date d, TimeContext c) {
  final a = c.recordDate;
  final t = c.tense;
  switch (d) {
    case _RelDay(:final offset):
      return _Days([plusDays(a, offset)], Precision.day, AnchorPolicy.recordDate, calendarRelative: true, relOffset: offset);
    case _Weekday(:final weekday, :final weekOffset):
      if (weekOffset != null) {
        return _Days([plusDays(_monday(a), 7 * weekOffset + weekday - 1)], Precision.day, AnchorPolicy.recordDate);
      }
      final past = plusDays(a, -_mod7(a.weekday - weekday));
      final next = plusDays(a, _mod7(weekday - a.weekday));
      final days = switch (t) { Tense.past => [past], Tense.planned => [next], _ => past == next ? [past] : [past, next] };
      return _Days(days, Precision.day, AnchorPolicy.recordDate);
    case _Weekend(:final weekOffset):
      List<DateTime> sats;
      if (weekOffset != null) {
        sats = [plusDays(_monday(a), 7 * weekOffset + 5)];
      } else {
        final past = plusDays(a, -_mod7(a.weekday - 6)); // 最近已开始的周末
        final next = a.weekday == 7 ? plusDays(a, -1) : plusDays(a, _mod7(6 - a.weekday)); // 所在或之后最近的周末
        sats = switch (t) { Tense.past => [past], Tense.planned => [next], _ => past == next ? [past] : [past, next] };
      }
      return _Days(sats, Precision.day, AnchorPolicy.recordDate, coarse: Span(sats.first, plusDays(sats.first, 2)));
    case _RelWeek(:final offset):
      final mon = plusDays(_monday(a), 7 * offset);
      return _Days([], Precision.week, AnchorPolicy.recordDate, coarse: Span(mon, plusDays(mon, 7)));
    case _RelMonth(:final offset, :final part):
      final ms = wall(a.year, a.month + offset);
      final next = wall(ms.year, ms.month + 1);
      final span = switch (part) {
        '初' => Span(ms, plusDays(ms, 10)),
        '中' => Span(plusDays(ms, 10), plusDays(ms, 20)),
        '底' => Span(plusDays(ms, 20), next),
        _ => Span(ms, next),
      };
      return _Days([], part == null ? Precision.month : Precision.day, AnchorPolicy.recordDate, coarse: span);
    case _RelYear(:final offset, :final part):
      final y = a.year + offset;
      final span = switch (part) {
        '初' => Span(wall(y, 1), wall(y, 2)),
        '中' => Span(wall(y, 6), wall(y, 8)), // lean: docs/08 未定义"年中"，暂取 6–7 月
        '底' => Span(wall(y, 12), wall(y + 1, 1)),
        _ => Span(wall(y, 1), wall(y + 1, 1)),
      };
      return _Days([], part == null ? Precision.year : Precision.month, AnchorPolicy.recordDate, coarse: span);
    case _Abs(:final year, :final month, day: final dd):
      if (dd == null) {
        // 只有月份（月份范围的端点）：年份按 #20 的时态规则在 A 前后取
        final m = month!;
        if (m < 1 || m > 12) throw _Unresolved('月份越界');
        final cands = [for (final y in [a.year - 1, a.year, a.year + 1]) wall(y, m)];
        final am = wall(a.year, a.month);
        final pick = switch (t) {
          Tense.past => cands.lastWhere((x) => !x.isAfter(am)),
          Tense.planned => cands.firstWhere((x) => !x.isBefore(am)),
          _ => wall(a.year, m),
        };
        return _Days([], Precision.month, AnchorPolicy.recordDate, coarse: Span(pick, wall(pick.year, pick.month + 1)));
      }
      if (month == null) {
        // #21：只有"N号"
        final m = switch (t) {
          Tense.past => dd > a.day ? wall(a.year, a.month - 1) : wall(a.year, a.month),
          Tense.planned => dd < a.day ? wall(a.year, a.month + 1) : wall(a.year, a.month),
          _ => wall(a.year, a.month),
        };
        if (!_valid(m.year, m.month, dd)) throw _Unresolved('${m.month} 月没有 $dd 号');
        return _Days([wall(m.year, m.month, dd)], Precision.day, AnchorPolicy.recordDate);
      }
      if (year != null) {
        if (!_valid(year, month, dd)) throw _Unresolved('日期不存在');
        return _Days([wall(year, month, dd)], Precision.day, AnchorPolicy.absolute);
      }
      // #20：无年份
      final cands = [for (final y in [a.year - 1, a.year, a.year + 1]) if (_valid(y, month, dd)) wall(y, month, dd)];
      if (cands.isEmpty) throw _Unresolved('日期不存在');
      int dist(DateTime x) => x.difference(a).inDays.abs();
      final pick = switch (t) {
        Tense.past => cands.where((x) => !x.isAfter(a)).lastOrNull,
        Tense.planned => cands.where((x) => !x.isBefore(a)).firstOrNull,
        _ => (cands.toList()..sort((x, y) => dist(x).compareTo(dist(y)))).first,
      };
      if (pick == null) throw _Unresolved('无合适年份');
      if (dist(pick) <= 183) return _Days([pick], Precision.day, AnchorPolicy.recordDate);
      final other = (cands.where((x) => x != pick).toList()..sort((x, y) => dist(x).compareTo(dist(y)))).first;
      return _Days([pick, other], Precision.day, AnchorPolicy.recordDate);
  }
}

/// 已校验的用户日期/精度 → 与解析规则相同的墙上时间区间。date 为日历日，不受日界线偏移。
TimeResult explicitTime(DateTime date, Precision precision, {int? startMin, int? endMin}) {
  final Span span;
  if (precision == Precision.minute || precision == Precision.hour || precision == Precision.partOfDay) {
    span = Span(_at(date, 0, startMin!), _at(date, 0, endMin ?? startMin + (precision == Precision.hour ? 60 : 1)));
  } else {
    final d = _resolveDate(switch (precision) {
      Precision.week => _RelWeek(0), Precision.month => _RelMonth(0, null), Precision.year => _RelYear(0, null),
      _ => _Abs(date.year, date.month, date.day),
    }, TimeContext(date, boundaryMin: 0));
    span = d.coarse ?? Span(d.days.single, plusDays(d.days.single, 1));
  }
  return TimeResult(Status.resolved, [span], precision: precision, anchor: AnchorPolicy.absolute);
}

/// 时间规则版本（写入 analysis_runs.time_rules_version 与 temporal_resolutions.rules_version）。
const timeRulesVersion = '08-v1.4';

/// 单个时刻的存在性检查：跳过的时刻顺延到之后最近的有效时刻并标歧义；重复的时刻标歧义。
(DateTime, bool) _checkDst(tz.Location loc, DateTime w) {
  final n = localMappings(loc, w);
  if (n == 1) return (w, false);
  if (n == 2) return (w, true);
  var x = w;
  for (var i = 0; i < 240 && localMappings(loc, x) == 0; i++) {
    x = x.add(const Duration(minutes: 1));
  }
  return (x, true);
}

/// 单个（非范围）表达式求值；返回候选与精度。
TimeResult _resolveExpr(_Expr e, TimeContext c, tz.Location loc) {
  final a = c.recordDate;
  final beforeBoundary = c.input.hour * 60 + c.input.minute < c.boundaryMin;
  final days = e.date == null ? null : _resolveDate(e.date!, c);

  if (e.part == null && e.clock == null) {
    final d = days!;
    if (d.coarse != null && d.days.length <= 1) {
      return TimeResult(Status.resolved, [d.coarse!], precision: d.precision, anchor: d.anchor);
    }
    if (d.coarse != null) {
      // 周末的两个候选
      return TimeResult(Status.ambiguous, [for (final s in d.days) Span(s, plusDays(s, 2))], precision: d.precision, anchor: d.anchor);
    }
    final spans = [for (final x in d.days) Span(x, plusDays(x, 1))];
    return TimeResult(spans.length == 1 ? Status.resolved : Status.ambiguous, spans, precision: d.precision, anchor: d.anchor);
  }
  if (days != null && days.days.isEmpty) throw _Unresolved('周/月/年不能再接时段或钟点');

  // 钟点换算
  int? hour;
  final clock = e.clock;
  if (clock != null && clock.dot && e.date == null && e.part == null && clock.hour == a.month && clock.minute == a.day) {
    throw _Unresolved('点号写法与记录日的"月.日"相同，可能是日期');
  }
  if (clock != null) {
    if (e.part != null) {
      hour = _hourWithPart(clock.hour, e.part!);
      if (hour == null) throw _Unresolved('时段与钟点矛盾：${e.part}${clock.hour}点');
    } else if (clock.explicit) {
      hour = clock.hour;
    }
  }
  final early = e.part == '凌晨' || (e.part == null && hour != null && hour * 60 + clock!.minute < c.boundaryMin);

  // 基准日：每个候选一个日历日期
  List<DateTime> bases;
  if (days == null) {
    bases = [early ? c.inputDay : a];
  } else if (early && days.calendarRelative) {
    // §2.1：凌晨与早于日界线的钟点按日历日锚定
    final o = days.relOffset;
    if (!beforeBoundary) {
      bases = [plusDays(c.inputDay, o)];
    } else if (o <= 0) {
      bases = [plusDays(c.inputDay, o)];
    } else {
      bases = [plusDays(c.inputDay, o - 1), plusDays(c.inputDay, o)];
    }
  } else {
    bases = days.days;
  }
  final anchor = days?.anchor ?? AnchorPolicy.recordDate;

  // 只有时段
  if (clock == null) {
    final (ps, pe) = _partHours[e.part]!;
    final spans = [for (final b in bases) Span(_at(b, ps), _at(b, pe))];
    return TimeResult(spans.length == 1 ? Status.resolved : Status.ambiguous, spans, precision: Precision.partOfDay, anchor: anchor);
  }

  var ambiguous = bases.length > 1;
  final List<DateTime> instants;
  var anchorOut = anchor;
  if (hour != null) {
    instants = [for (final b in bases) _at(b, hour, clock.minute)];
  } else if (days == null) {
    // #22：单独的裸钟点 → 上午/下午两个候选，过去取 ≤T 最近者、计划取 ≥T 最近者
    final h12 = clock.hour % 12;
    final all = [
      for (var dd = -1; dd <= 1; dd++)
        for (final hh in [h12, h12 + 12]) _at(plusDays(c.inputDay, dd), hh, clock.minute)
    ];
    DateTime pick(Iterable<DateTime> xs) => switch (c.tense) {
          Tense.past => xs.where((x) => !x.isAfter(c.input)).reduce((p, q) => p.isAfter(q) ? p : q),
          Tense.planned => xs.where((x) => !x.isBefore(c.input)).reduce((p, q) => p.isBefore(q) ? p : q),
          _ => xs.reduce((p, q) => p.difference(c.input).abs() <= q.difference(c.input).abs() ? p : q),
        };
    final first = pick(all);
    final second = pick(all.where((x) => x.hour != first.hour));
    instants = [first, second];
    ambiguous = true;
    anchorOut = AnchorPolicy.inputInstant;
  } else {
    // 有日期的裸钟点（"明天三点"）：两个候选都在当天。lean: docs/08 未规定首选，7–11 点优先上午，其余优先下午
    final h12 = clock.hour % 12;
    final am = h12 >= 7 && h12 <= 11;
    instants = [
      for (final b in bases) ...[_at(b, am ? h12 : h12 + 12, clock.minute), _at(b, am ? h12 + 12 : h12, clock.minute)]
    ];
    ambiguous = true;
  }
  final checked = <DateTime>[];
  for (final x in instants) {
    final (y, amb) = _checkDst(loc, x);
    if (amb) ambiguous = true;
    checked.add(y);
  }
  return TimeResult(ambiguous ? Status.ambiguous : Status.resolved, [for (final x in checked) Span(x, x.add(_min1))],
      precision: Precision.minute, anchor: anchorOut, reason: ambiguous ? '需要确认' : '');
}

// ───────────── 范围（#26/#27） ─────────────

Precision _coarser(Precision? a, Precision? b) => Precision.values[[a?.index ?? 0, b?.index ?? 0].reduce((x, y) => x > y ? x : y)];

TimeResult _resolveRange(String xs, String ys, TimeContext c, tz.Location loc) {
  _Expr? xe, ye;
  TimeResult xr;
  String? yErr;
  try {
    xe = _parseSingle(xs);
    xr = _resolveExpr(xe, c, loc);
  } on _Unresolved catch (err) {
    xr = _unresolved(err.reason);
  }
  try {
    ye = _parseSingle(ys);
  } on _Unresolved catch (err) {
    yErr = err.reason;
  }
  if (xr.status == Status.unresolved || ye == null) {
    // 一端无法解析：只保留另一端为 when，范围标 unresolved
    if (xr.status == Status.unresolved && ye != null) {
      try {
        final only = _resolveExpr(ye, c, loc);
        return _unresolved('范围起点无法解析', only.candidates.take(1).toList());
      } on _Unresolved {
        return _unresolved('范围两端都无法解析');
      }
    }
    return _unresolved(yErr ?? '范围终点无法解析', xr.candidates.take(1).toList());
  }

  final pairs = <Span>[];
  Precision? yPrec;
  for (final x in xr.candidates) {
    final List<DateTime> yEnds; // 终点（左闭右开的 end）
    if (xe!.clock != null || ye.clock != null) {
      // 钟点范围：Y 缺日期继承 X 的日期，缺时段时取 X 之后最近的那个钟点
      if (ye.clock == null) return _unresolved('钟点范围终点缺钟点', [x]);
      if (ye.date != null) {
        final r = _tryResolve(ye, c, loc);
        if (r == null) return _unresolved('范围终点无法解析', [x]);
        yEnds = [for (final s in r.candidates) s.start];
      } else {
        final base = dayOf(x.start);
        final yc = ye.clock!;
        DateTime y;
        if (ye.part != null || yc.explicit) {
          final h = ye.part != null ? _hourWithPart(yc.hour, ye.part!) : yc.hour;
          if (h == null) return _unresolved('范围终点时段与钟点矛盾', [x]);
          y = _at(base, h, yc.minute);
          if (!y.isAfter(x.start)) y = plusDays(y, 1);
        } else {
          final h12 = yc.hour % 12;
          y = [for (var dd = 0; dd <= 1; dd++) for (final hh in [h12, h12 + 12]) _at(plusDays(base, dd), hh, yc.minute)]
              .where((t) => t.isAfter(x.start))
              .reduce((p, q) => p.isBefore(q) ? p : q);
        }
        yEnds = [_checkDst(loc, y).$1];
      }
      yPrec = Precision.minute;
    } else if (xe.date is _Weekday && ye.date is _Weekday && (ye.date as _Weekday).weekOffset == null) {
      // 星期范围：Y = X 之后（含当天）最近的那个星期几
      final yd = plusDays(x.start, _mod7((ye.date as _Weekday).weekday - x.start.weekday));
      yEnds = [plusDays(yd, 1)];
      yPrec = Precision.day;
    } else if (xe.date is _Abs && ye.date is _Abs) {
      // 日期 / 月份范围：Y 缺月份继承 X 的月份，缺年份继承 X 的年份；继承后 Y < X 按缺失的最大单位进位
      final xa = xe.date as _Abs, ya = ye.date as _Abs;
      if (xa.day == null) {
        if (ya.day != null || ya.month == null) return _unresolved('月份范围两端不一致', [x]);
        var ym = wall(ya.year ?? x.start.year, ya.month!);
        if (ya.year == null && ym.isBefore(dayOf(x.start))) ym = wall(ym.year + 1, ym.month);
        yEnds = [wall(ym.year, ym.month + 1)];
        yPrec = Precision.month;
      } else {
        final yy = ya.year ?? x.start.year;
        final mm = ya.month ?? x.start.month;
        if (ya.day == null || !_valid(yy, mm, ya.day!)) return _unresolved('范围终点日期不存在', [x]);
        var yd = wall(yy, mm, ya.day!);
        if (yd.isBefore(dayOf(x.start))) {
          if (ya.month == null) {
            yd = wall(yy, mm + 1, ya.day!);
          } else if (ya.year == null) {
            yd = wall(yy + 1, mm, ya.day!);
          }
        }
        if (yd.day != ya.day) return _unresolved('范围终点日期不存在', [x]);
        yEnds = [plusDays(yd, 1)];
        yPrec = Precision.day;
      }
    } else {
      final r = _tryResolve(ye, c, loc);
      if (r == null) return _unresolved('范围终点无法解析', [x]);
      yEnds = [for (final s in r.candidates) s.end];
      yPrec = r.precision;
    }
    for (final y in yEnds) {
      pairs.add(Span(x.start, y));
    }
  }
  if (pairs.length > 4) return _unresolved('范围候选超过 4 个');
  final prec = _coarser(xr.precision, yPrec);
  return TimeResult(pairs.length == 1 && xr.status == Status.resolved ? Status.resolved : Status.ambiguous, pairs,
      precision: prec, anchor: xr.anchor, isRange: true);
}

TimeResult? _tryResolve(_Expr e, TimeContext c, tz.Location loc) {
  try {
    final r = _resolveExpr(e, c, loc);
    return r.status == Status.unresolved ? null : r;
  } on _Unresolved {
    return null;
  }
}

// ───────────── 入口 ─────────────

const _unparsed = {'过几天', '前几天', '最近', '那天', '改天', '以后', '之前', '以前', '后来', '吃完饭后'};

String _normalize(String s) {
  final b = StringBuffer();
  for (final r in s.runes) {
    if (r >= 0xFF10 && r <= 0xFF19) {
      b.writeCharCode(r - 0xFF10 + 0x30); // 全角数字
    } else if (r == 0xFF1A) {
      b.write(':');
    } else if (r == 0xFF5E || r == 0x301C) {
      b.write('~');
    } else if (r != 0x20 && r != 0x3000) {
      b.writeCharCode(r);
    }
  }
  return b.toString();
}

/// 全天整理（docs/m3-day-summary-plan §4.4）：一个时间词 → 从这一天 0 点起的分钟数；早于日界线的算次日（可超过 1440）。
/// 时段取时间词自带的，没有就用模型给的 [slot]（凌晨…深夜；"无"不算）；都没有的裸钟点在上下午之间取不晚于
/// [cardMin]（出处卡片的记录时刻，同样从这一天 0 点算）的最近者。"多 / 左右 / 前后 / 差不多 / 快…" → approx。
/// 不是钟点、时段矛盾、指向别的日子 → null。
({int min, bool approx})? dayClockMinutes(String surface, {String? slot, required int cardMin, int boundaryMin = 240}) {
  var s = _normalize(surface), approx = false;
  final pre = RegExp(r'^(大概|大约|差不多|约莫|约|快)').firstMatch(s);
  if (pre != null) {
    approx = true;
    s = s.substring(pre.end);
  }
  final suf = RegExp(r'(左右|前后|差不多|多钟|多|来钟)$').firstMatch(s);
  if (suf != null && suf.start > 0) {
    approx = true;
    s = s.substring(0, suf.start);
  }
  int adj(int m) => m < boundaryMin ? m + 1440 : m;
  try {
    final e = _parseSingle(s), c = e.clock;
    if (c == null || (e.date != null && !(e.date is _RelDay && (e.date as _RelDay).offset == 0))) return null;
    final part = e.part ?? (_partHours.containsKey(slot) ? slot : null);
    if (part != null) {
      final h = _hourWithPart(c.hour, part);
      return h == null ? null : (min: adj(h * 60 + c.minute), approx: approx);
    }
    if (c.explicit) return (min: adj(c.hour * 60 + c.minute), approx: approx);
    final xs = [for (final h in [c.hour % 12, c.hour % 12 + 12]) adj(h * 60 + c.minute)]..sort();
    final ok = xs.where((x) => x <= cardMin);
    return (min: ok.isEmpty ? xs.first : ok.last, approx: approx);
  } on _Unresolved {
    return null;
  }
}

/// 解析一个时间表达式（schema v3 的 time_mentions.surface）。
TimeResult resolveTime(String surface, TimeContext c) {
  final loc = tz.getLocation(c.tzName);
  var s = _normalize(surface);
  if (s.isEmpty || _unparsed.contains(s)) return _unresolved('无法确定的时间：$surface');
  try {
    // #9 刚才
    if (s == '刚才' || s == '刚刚') {
      final t = epochToLocal(loc, localToEpoch(loc, c.input) - 3600000);
      return TimeResult(Status.resolved, [Span(t, c.input)], precision: Precision.hour, anchor: AnchorPolicy.inputInstant);
    }
    // #10 N 分钟/小时 前/后（±10%）
    final ri = RegExp('^($_n|半)个?(分钟|小时|钟头)(前|后|以前|以后|之前|之后)\$').firstMatch(s);
    if (ri != null) {
      final unitMin = ri.group(2) == '分钟' ? 1 : 60;
      final minutes = ri.group(1) == '半' ? 30 : _num(ri.group(1)!) * unitMin;
      final sign = ri.group(3)!.contains('前') ? -1 : 1;
      final t0 = localToEpoch(loc, c.input);
      final near = epochToLocal(loc, t0 + sign * (minutes * 0.9 * 60000).round());
      final far = epochToLocal(loc, t0 + sign * (minutes * 1.1 * 60000).round());
      final span = sign < 0 ? Span(far, near) : Span(near, far);
      return TimeResult(Status.resolved, [span],
          precision: minutes < 60 ? Precision.minute : Precision.hour, anchor: AnchorPolicy.inputInstant);
    }
    // #28 时长
    final partDur = RegExp(r'^(一整天|整天|一天|一下午|一上午|一晚上|一早上|半天)$').firstMatch(s);
    if (partDur != null) {
      final whole = const {'一整天', '整天', '一天'}.contains(s);
      return TimeResult(Status.unresolved, const [], role: Role.duration, reason: '只有时长',
          precision: whole ? Precision.day : Precision.partOfDay, duration: whole ? const Duration(days: 1) : null);
    }
    final dur = RegExp('^($_n|半)个?(分钟|小时|钟头|天)(半)?\$').firstMatch(s);
    if (dur != null) {
      final unit = switch (dur.group(2)) { '分钟' => 1, '天' => 1440, _ => 60 };
      final n = dur.group(1) == '半' ? 0.5 : _num(dur.group(1)!).toDouble();
      final total = ((n + (dur.group(3) == null ? 0 : 0.5)) * unit).round();
      return TimeResult(Status.unresolved, const [], role: Role.duration, duration: Duration(minutes: total), reason: '只有时长');
    }
    // #29 大概/左右/前后
    var approx = false;
    final ap = RegExp(r'^(大概|大约|差不多|约莫|约)').firstMatch(s);
    if (ap != null) {
      approx = true;
      s = s.substring(ap.end);
    }
    final as = RegExp(r'(左右|前后)$').firstMatch(s);
    if (as != null) {
      approx = true;
      s = s.substring(0, as.start);
    }
    // #30 之前/前 → deadline
    var deadline = false;
    final dl = RegExp(r'(之前|以前|前)$').firstMatch(s);
    if (dl != null && dl.start > 0) {
      deadline = true;
      s = s.substring(0, dl.start);
    }
    if (s.isEmpty) return _unresolved('无法确定的时间：$surface');

    TimeResult r;
    final sep = RegExp(r'到|至|~|—|–').firstMatch(s) ??
        (RegExp(r'^\d{4}-\d{1,2}-\d{1,2}$').hasMatch(s) ? null : RegExp('-').firstMatch(s));
    if (sep != null) {
      final x = s.substring(0, sep.start).replaceFirst(RegExp('^从'), '');
      r = _resolveRange(x, s.substring(sep.end), c, loc);
    } else {
      r = _resolveExpr(_parseSingle(s), c, loc);
    }
    if (approx && r.status != Status.unresolved) {
      const half = Duration(minutes: 30);
      final point = r.precision == Precision.minute;
      r = TimeResult(r.status, [for (final x in r.candidates) Span(x.start.subtract(half), (point ? x.start : x.end).add(half))],
          precision: _coarser(r.precision, Precision.hour), anchor: r.anchor, reason: r.reason, isRange: r.isRange);
    }
    if (deadline && r.status != Status.unresolved) {
      // deadline 只有终点（start = end）：钟点取该时刻，其余取区间终点（"月底前" = 月末 24:00）
      final point = r.precision == Precision.minute;
      r = TimeResult(r.status, [for (final x in r.candidates) Span(point ? x.start : x.end, point ? x.start : x.end)],
          precision: r.precision, anchor: r.anchor, role: Role.deadline, reason: r.reason);
    }
    return r;
  } on _Unresolved catch (e) {
    return _unresolved(e.reason);
  }
}

/// §5.1：一个事件的多个时间（只传 target='event' 的原文）。范围 > 单点 > 时长；同精度且不重叠 → ambiguous；
/// deadline 不作为发生时间；单点（钟点）+ 时长 → 终点 = 起点 + 时长；时段型时长（一下午）不算终点。
TimeResult resolveEvent(List<String> surfaces, TimeContext c) {
  final rs = [for (final s in surfaces) resolveTime(s, c)];
  final whens = rs.where((r) => r.role == Role.when && r.status != Status.unresolved).toList()
    ..sort((a, b) => a.isRange != b.isRange ? (a.isRange ? -1 : 1) : a.precision!.index.compareTo(b.precision!.index));
  if (whens.isEmpty) return _unresolved('没有可用的发生时间');
  final best = whens.first;
  final rivals = whens.skip(1).where((r) => r.isRange == best.isRange && r.precision == best.precision);
  bool overlap(Span a, Span b) => a.start.isBefore(b.end) && b.start.isBefore(a.end);
  final clash = rivals.where((r) => !overlap(r.span!, best.span!)).toList();
  if (clash.isNotEmpty) {
    return TimeResult(Status.ambiguous, [best.span!, for (final r in clash) r.span!],
        precision: best.precision, anchor: best.anchor, reason: '同一事件有多个不重叠的时间');
  }
  final dur = rs.where((r) => r.role == Role.duration && r.duration != null).firstOrNull?.duration;
  if (dur == null || best.isRange || best.precision != Precision.minute) return best;
  return TimeResult(best.status, [for (final x in best.candidates) Span(x.start, x.start.add(dur))],
      precision: best.precision, anchor: best.anchor, reason: best.reason);
}

/// §2.2：事件的发生归属日（null = 跨多日，显示在区间起始日的"这段时间"小节）。
DateTime? occurrenceDate(TimeResult r, TimeContext c) {
  final s = r.span;
  if (r.role != Role.when || s == null || r.status == Status.unresolved) return c.recordDate;
  return switch (r.precision) {
    Precision.minute || Precision.hour || Precision.partOfDay => logicalDate(s.start, c.boundaryMin),
    Precision.day => s.end.difference(s.start).inDays <= 1 ? dayOf(s.start) : null,
    _ => null,
  };
}
