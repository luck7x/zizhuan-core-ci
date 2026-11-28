// 启动审计（06 §8.1 第 4 条）：进程被杀后把任务与轮次修回一致的状态。打开数据库后、启动执行器前调用一次。
import '../../../../infra/src/db/store.dart';

class AuditReport {
  int requeued = 0, runsClosed = 0, mismatched = 0;
  bool get clean => requeued + runsClosed + mismatched == 0;
  @override
  String toString() => 'requeued=$requeued runsClosed=$runsClosed mismatched=$mismatched';
}

Future<AuditReport> startupAudit(Store s) => s.tx(() async {
      final r = AuditReport();
      // 1. 先保护当前轮次：某张卡的 current_run 却没有结局或没有结束时间（发布事务之外不该出现）→ 按卡片状态补上。
      //    后面几步都不会再动它：别的行引用错了，也不能让一个已经发布的轮次被作废。
      r.runsClosed += await s.x(
          "UPDATE analysis_runs SET finished_utc_ms=COALESCE(finished_utc_ms, ?1), outcome=COALESCE(outcome, (SELECT CASE WHEN c.analysis_state IN ('done','partial','fallback') "
          "THEN c.analysis_state END FROM cards c WHERE c.current_run_id=analysis_runs.id), 'done') "
          "WHERE (outcome IS NULL OR finished_utc_ms IS NULL) AND id IN (SELECT current_run_id FROM cards WHERE current_run_id IS NOT NULL)",
          [s.now]);
      // 2. 任务指向的 run 与任务的卡、revision、generation 不一致 → 任务取消；run 作废（当前轮次除外）
      final bad = await s.q('SELECT j.id, j.run_id FROM processing_jobs j JOIN analysis_runs r ON r.id=j.run_id '
          "WHERE j.kind='analyze_card' AND (r.card_id<>j.subject_id OR r.card_revision<>j.target_revision OR r.generation<>j.generation)");
      for (final b in bad) {
        await s.x("UPDATE processing_jobs SET state='cancelled', lease_token=NULL, lease_until_utc_ms=NULL, finished_utc_ms=? WHERE id=? AND state NOT IN ('done','dead','cancelled')", [s.now, b['id']]);
        await s.x("UPDATE analysis_runs SET outcome='superseded', finished_utc_ms=? WHERE id=? AND outcome IS NULL AND id NOT IN (SELECT current_run_id FROM cards WHERE current_run_id IS NOT NULL)", [s.now, b['run_id']]);
        r.mismatched++;
      }
      // 3. 上次进程留下的 running 任务：执行者已经不在了，放回队列（保留 run 与检查点，下次领取续跑）
      r.requeued = await s.x("UPDATE processing_jobs SET state='queued', lease_token=NULL, lease_until_utc_ms=NULL WHERE state='running'");
      // 4. 终态任务的 run 没有结局（done 而不是任何卡的当前轮次 → 它的结果没有被采用）
      for (final (state, outcome) in [('cancelled', 'superseded'), ('dead', 'failed'), ('done', 'superseded')]) {
        r.runsClosed += await s.x(
            'UPDATE analysis_runs SET outcome=?1, finished_utc_ms=?2 WHERE outcome IS NULL AND id IN (SELECT run_id FROM processing_jobs WHERE state=?3 AND run_id IS NOT NULL)',
            [outcome, s.now, state]);
      }
      // 5. 没有任何任务指向、也没有结局的 run → 作废（当前轮次已在第 1 步处理；排队或重试中的任务指向的 run 不动）
      // 6. 有结局但没有结束时间的终态 run → 补上结束时间
      r.runsClosed += await s.x(
          "UPDATE analysis_runs SET outcome='superseded', finished_utc_ms=? WHERE outcome IS NULL AND id NOT IN (SELECT run_id FROM processing_jobs WHERE run_id IS NOT NULL)", [s.now]);
      r.runsClosed += await s.x('UPDATE analysis_runs SET finished_utc_ms=? WHERE outcome IS NOT NULL AND finished_utc_ms IS NULL', [s.now]);
      return r;
    });
