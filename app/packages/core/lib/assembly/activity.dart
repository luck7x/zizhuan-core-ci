// AI 在做什么（docs/progress-plan.md §4）：正在跑、排着、等着再试、等设置的任务，和刚做完的。给界面看，只读。
import '../day/src/day_summary_jobs.dart' show dayPeopleWaitError;
import '../infra/src/db/store.dart';
import '../infra/src/jobs/job_queue.dart';
import '../infra/src/jobs/service_pause.dart' show servicePaused;
import '../people/src/projection/card_people_source.dart' show peopleGivenUpSql, peopleWantedSql;
import 'assembly.dart' show modelServiceKinds;

/// 一件事。[state]：running / queued / retry（没成功，[nextMs] 再试）/ hold（等前面的做完、等明天的额度、等填好服务，原因在 [error]）/ done。
class AiWork {
  const AiWork({required this.id, required this.kind, required this.subject, required this.state, this.error, this.attempt = 0, this.nextMs, this.startedMs, this.doneMs});
  final String id, kind, subject, state;
  final String? error;
  final int attempt; // 已经没成功几次
  final int? nextMs, startedMs, doneMs;
}

/// 正在跑的在前，然后按执行的次序；刚做完的（一小时内最多 8 件，新的在前）在最后。
Future<List<AiWork>> readAiWork(Store s) async {
  final marks = List.filled(modelServiceKinds.length, '?').join(',');
  AiWork of(Row r, String state) => AiWork(id: r['id'] as String, kind: r['kind'] as String, subject: r['subject_id'] as String, state: state, error: r['last_error_class'] as String?,
      attempt: r['attempt'] as int, nextMs: r['next_attempt_utc_ms'] as int?, startedMs: KindJobQueue.startedMs[r['id']], doneMs: r['finished_utc_ms'] as int?);
  return [
    for (final r in await s.q("SELECT * FROM processing_jobs WHERE kind IN ($marks) AND state IN ('queued','running','retry_wait','waiting_dependency') "
        "ORDER BY state='running' DESC, created_utc_ms, rowid", modelServiceKinds))
      of(r, switch (r['state']) {
        'retry_wait' => const {dayPeopleWaitError, 'quota'}.contains(r['last_error_class']) ? 'hold' : 'retry',
        'waiting_dependency' => 'hold',
        final Object? state => state as String,
      }),
    for (final r in await s.q("SELECT * FROM processing_jobs WHERE kind IN ($marks) AND state='done' AND finished_utc_ms>? ORDER BY finished_utc_ms DESC LIMIT 8",
        [...modelServiceKinds, s.now - 3600000]))
      of(r, 'done'),
  ];
}

/// 还有事要接着做吗（滑到后台要不要留着，docs/progress-plan.md §5）：在跑的、排着的、两分钟内会再试的、断网在等的、要重新整理的，
/// 和刚写完、过一分钟就要认人的卡。服务暂停了就没有。
Future<bool> aiBusySoon(Store s) async {
  if (await servicePaused(s)) return false;
  final marks = List.filled(modelServiceKinds.length, '?').join(',');
  return (await s.q(
          "SELECT 1 WHERE EXISTS (SELECT 1 FROM processing_jobs WHERE kind IN ($marks) AND (state IN ('queued','running') OR state='retry_wait' AND (next_attempt_utc_ms<=? "
          "OR last_error_class='network'))) OR EXISTS (SELECT 1 FROM redo_days WHERE done_utc_ms IS NULL) OR EXISTS (SELECT 1 FROM cards c JOIN card_people_state st ON st.card_id=c.id "
          'WHERE $peopleWantedSql AND NOT ($peopleGivenUpSql) AND st.requested_utc_ms>?)',
          [...modelServiceKinds, s.now + 120000, s.now - 600000]))
      .isNotEmpty;
}
