// 逻辑日与日界线、本地墙上时间 ↔ 绝对时刻、点号钟点的语境判断（docs/08-时间规则.md §2、§5.3、#23）。
// 约定：本地墙上时间一律用 DateTime.utc(...) 承载（只当"年月日时分"容器，不代表 UTC），避免宿主机时区干扰。
import 'package:timezone/timezone.dart' as tz;

DateTime wall(int y, int m, [int d = 1, int h = 0, int mi = 0]) => DateTime.utc(y, m, d, h, mi);
DateTime dayOf(DateTime t) => wall(t.year, t.month, t.day);
DateTime plusDays(DateTime t, int n) => wall(t.year, t.month, t.day + n, t.hour, t.minute);
/// §2：按本地墙上时间与日界线求逻辑日（不做"减 4 小时"算术）。
DateTime logicalDate(DateTime local, int boundaryMin) =>
    local.hour * 60 + local.minute < boundaryMin ? plusDays(dayOf(local), -1) : dayOf(local);

/// §5.3：本地时刻在时区里有几种对应（0 = 被跳过，2 = 重复）。
int localMappings(tz.Location loc, DateTime w) {
  final ms = w.millisecondsSinceEpoch;
  final offs = {loc.timeZone(ms - 43200000).offset, loc.timeZone(ms + 43200000).offset};
  return offs.where((o) => loc.timeZone(ms - o.inMilliseconds).offset == o).length;
}

/// 本地 → 绝对时刻（重复时取较早的那次）。
int localToEpoch(tz.Location loc, DateTime w) {
  final ms = w.millisecondsSinceEpoch;
  final offs = {loc.timeZone(ms - 43200000).offset, loc.timeZone(ms + 43200000).offset}.toList()
    ..sort((x, y) => y.compareTo(x)); // 偏移大者对应较早的绝对时刻
  for (final o in offs) {
    if (loc.timeZone(ms - o.inMilliseconds).offset == o) return ms - o.inMilliseconds;
  }
  return ms - offs.last.inMilliseconds;
}

DateTime epochToLocal(tz.Location loc, int epoch) =>
    DateTime.fromMillisecondsSinceEpoch(epoch + loc.timeZone(epoch).offset.inMilliseconds, isUtc: true);

/// 本地墙上时间（本文件里一律用 isUtc 的 DateTime 表示）↔ 绝对时刻（UTC 毫秒）。
int wallToUtcMs(String tzName, DateTime wall) => localToEpoch(tz.getLocation(tzName), wall);
DateTime utcMsToWall(String tzName, int utcMs) => epochToLocal(tz.getLocation(tzName), utcMs);

final _dotIn = RegExp(r'\d\.\d{2}');
final _numBefore = RegExp(r'[0-9.vV第版]$');
final _numAfter = RegExp(r'^\s*(?:[0-9.%‰元块角毛分秒米里斤克吨倍号日个件次岁度°公千万亿]|[kKcCmM][mMgG]|[gGmMkK][bB])');

/// #23：含点号钟点的时间词在原文里前后紧挨着数字、小数点、版本号或单位（"2.50 元""v1.20""10.25km"）时不是钟点。
/// [before]/[after] 是原文里这个时间词前后的文字。
bool dotNumberInContext(String surface, String before, String after) =>
    _dotIn.hasMatch(surface) && (_numBefore.hasMatch(before) || _numAfter.hasMatch(after));
