// 外部服务的自然日请求额度（北京时间换日）：实际 HTTP 请求前预占；凭据问题与额度等待不消耗传输重试次数。
// 由原 pipeline/thread_jobs.dart 拆出，算法与 settings 键不变；各业务的额度（如人物资料每天 20 次）由业务模块自己定。
import '../../../base/src/logical_day.dart';
import '../db/store.dart';

/// Cloudflare clef（决策）每天 2000 次，人物与事件线共用。
Future<bool> reserveClefRequest(Store s) => reserveRequest(s, 'clef');

/// 预占 [units] 次；当天已用加上它超过 [limit] 时不预占、返回 false。键是 settings 里的 `<service>_requests:<日期>`。
Future<bool> reserveRequest(
  Store s,
  String service, {
  int units = 1,
  int limit = 2000,
}) async {
  if (units <= 0) throw ArgumentError.value(units, 'units');
  final wall = utcMsToWall('Asia/Shanghai', s.now),
      day = wall.toIso8601String().substring(0, 10);
  final name = '${service}_requests:$day';
  final rows = await s.q('SELECT value_json FROM settings WHERE name=?', [
    name,
  ]);
  final used = rows.isEmpty
      ? 0
      : int.parse(rows.single['value_json'] as String);
  if (used + units > limit) return false;
  await s.x(
    'INSERT INTO settings (name,value_json) VALUES (?,?) ON CONFLICT(name) DO UPDATE SET value_json=excluded.value_json',
    [name, '${used + units}'],
  );
  return true;
}

/// 额度用完后下一次可以再试的时间：北京时间次日零点。
int nextClefDay(Store s) {
  final wall = utcMsToWall('Asia/Shanghai', s.now);
  return wallToUtcMs(
    'Asia/Shanghai',
    DateTime.utc(wall.year, wall.month, wall.day + 1),
  );
}
