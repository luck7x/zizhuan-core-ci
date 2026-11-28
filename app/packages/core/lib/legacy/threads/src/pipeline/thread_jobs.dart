// 事件线归属任务的排队与唤醒。通用队列、额度在 infra/src/jobs（原文件拆分见 architecture §4.1）。
import '../../../../infra/src/db/store.dart';

/// resolve_threads 永不占用 analysis_runs（run_id 恒为 NULL）。调用方事务内排队。
Future<String?> enqueueThreadResolution(Store s, String cardId) async {
  final cards = await s.q(
    'SELECT c.* FROM cards c JOIN analysis_runs r ON r.id=c.current_run_id WHERE c.id=? AND c.deleted_utc_ms IS NULL AND r.card_revision=c.revision',
    [cardId],
  );
  if (cards.isEmpty) return null;
  final c = cards.single;
  final old = await s.q(
    "SELECT id,state FROM processing_jobs WHERE kind='resolve_threads' AND subject_id=? AND state IN ('queued','running','retry_wait','waiting_dependency')",
    [cardId],
  );
  if (old.isNotEmpty) {
    if (old.single['state'] != 'running') {
      await s.x(
        "UPDATE processing_jobs SET state='queued', target_revision=?, generation=?, next_attempt_utc_ms=NULL, last_error_class=NULL WHERE id=?",
        [c['revision'], c['analysis_generation'], old.single['id']],
      );
    }
    return old.single['id'] as String;
  }
  final id = s.newId();
  await s.x(
    "INSERT INTO processing_jobs (id,kind,subject_id,target_revision,generation,idempotency_key,state,created_utc_ms) VALUES (?, 'resolve_threads', ?, ?, ?, ?, 'queued', ?)",
    [
      id,
      cardId,
      c['revision'],
      c['analysis_generation'],
      'resolve:$cardId',
      s.now,
    ],
  );
  return id;
}

Future<void> enqueueRecentThreadResolutions(Store s) async {
  for (final c in await s.q(
    'SELECT id FROM cards WHERE deleted_utc_ms IS NULL AND input_utc_ms>=? AND current_run_id IS NOT NULL',
    [s.now - const Duration(days: 30).inMilliseconds],
  )) {
    await enqueueThreadResolution(s, c['id'] as String);
  }
}

Future<int> wakeThreadResolutions(Store s) => s.x(
  "UPDATE processing_jobs SET state='queued', last_error_class=NULL "
  "WHERE kind IN ('resolve_threads','suggest_threads','person_info','resolve_people') AND state='waiting_dependency' AND last_error_class IN ('credentials','auth','paymentRequired','blockedUserAgent')",
);
