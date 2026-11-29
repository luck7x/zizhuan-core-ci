// 当天页想法区的任务状态（docs/thoughts-plan.md §5 T4d、T5）：这一天最新的想法任务，加上最近一次成功的记录。
import '../../../infra/src/db/store.dart';
import '../../../infra/src/jobs/service_pause.dart';
import '../jobs/day_thoughts_jobs.dart' show dayThoughtsKind;

class ThoughtDayStatus {
  const ThoughtDayStatus({this.jobState, this.errorClass, this.nextAttemptUtcMs, this.doneUtcMs, this.candidates, this.changed = false,
      this.servicePaused = false});
  final String? jobState; // 最新任务：queued / running / retry_wait / waiting_dependency / done / dead / cancelled；null = 没排过
  final String? errorClass; // retry_wait 的 quota = 等每日额度；其它是请求失败的分类
  final int? nextAttemptUtcMs;
  final int? doneUtcMs, candidates; // 最近一次成功的时间与划出的条数（零条也记）
  final bool changed; // 卡片改过、还没按新内容找（自动入口到期后会找）
  final bool servicePaused; // 识别服务暂停（密钥错误、欠费、被拦截）：排着的任务不会被领取
}

Future<ThoughtDayStatus> readThoughtDayStatus(Store s, String date) async {
  final job = (await s.q(
    'SELECT state, last_error_class, next_attempt_utc_ms FROM processing_jobs WHERE kind=? AND subject_id=? ORDER BY created_utc_ms DESC, rowid DESC LIMIT 1',
    [dayThoughtsKind, date],
  )).firstOrNull;
  final day = (await s.q('SELECT dirty_utc_ms, done_utc_ms, candidates FROM thought_days WHERE logical_date=?', [date])).firstOrNull;
  return ThoughtDayStatus(
    jobState: job?['state'] as String?,
    errorClass: job?['last_error_class'] as String?,
    nextAttemptUtcMs: job?['next_attempt_utc_ms'] as int?,
    doneUtcMs: day?['done_utc_ms'] as int?,
    candidates: day?['candidates'] as int?,
    changed: day?['dirty_utc_ms'] != null,
    servicePaused: await servicePaused(s),
  );
}
