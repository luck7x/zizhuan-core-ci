// 通用任务队列（06 §8.1、§8.3）：按种类（kind）领取、续租、结算与退避重试。排什么任务、失败对业务意味着什么由各模块自己定。
// 由原 pipeline/queue.dart（租约、退避）与 pipeline/thread_jobs.dart、thread_resolver.dart（原 ThreadJobQueue、ThreadRunResult）拆出，SQL 不变（architecture §4.1）。
import '../db/store.dart';

const leaseMs = 60000;

/// 传输类错误的退避（06 §8.3）：第 n 次失败后等待；第 6 次失败 → dead。
/// `processing_jobs.attempt` 记的是**已发生的传输失败次数**（含同一轮里的立即重试），不是领取次数：被接管、重启续跑不消耗预算。
const backoffMs = [30000, 120000, 600000, 3600000, 21600000];

/// 执行一个任务的结果。
enum JobRunResult { done, waiting, retry, dead, superseded, lost }

/// 一种任务的队列。[claim] 领到的行带 lease_token；之后的写操作都先校验令牌。
class KindJobQueue {
  KindJobQueue(this.s, {required this.kind});
  final Store s;
  final String kind;
  Future<Row?> claim() => s.tx(() async {
    final token = s.newId();
    return (await s.xr(
      "UPDATE processing_jobs SET state='running',lease_token=?1,lease_until_utc_ms=?2+$leaseMs WHERE id=("
      "SELECT id FROM processing_jobs WHERE kind=?3 AND (state='queued' OR (state='retry_wait' AND next_attempt_utc_ms<=?2) "
      "OR (state='running' AND lease_until_utc_ms<?2)) ORDER BY created_utc_ms,rowid LIMIT 1) RETURNING *",
      [token, s.now, kind],
    )).firstOrNull;
  });
  Future<bool> holds(Row job) async => (await s.q(
    'SELECT 1 FROM processing_jobs WHERE id=? AND lease_token=? AND lease_until_utc_ms>=?',
    [job['id'], job['lease_token'], s.now],
  )).isNotEmpty;
  Future<bool> renew(Row job) async =>
      await s.x(
        'UPDATE processing_jobs SET lease_until_utc_ms=? WHERE id=? AND lease_token=? AND lease_until_utc_ms>=?',
        [s.now + leaseMs, job['id'], job['lease_token'], s.now],
      ) ==
      1;
  Future<void> settle(
    Row job,
    String state, {
    String? error,
    int? next,
    int? attempt,
  }) => s.x(
    'UPDATE processing_jobs SET state=?,lease_token=NULL,lease_until_utc_ms=NULL,last_error_class=?,next_attempt_utc_ms=?,attempt=COALESCE(?,attempt),finished_utc_ms=? WHERE id=? AND lease_token=?',
    [
      state,
      error,
      next,
      attempt,
      const {'done', 'dead', 'cancelled'}.contains(state) ? s.now : null,
      job['id'],
      job['lease_token'],
    ],
  );
  Future<String> fail(Row job, String error, {bool permanent = false}) =>
      s.tx(() async {
        if (!await holds(job)) return 'lost';
        final n = (job['attempt'] as int) + 1,
            dead = permanent || n > backoffMs.length;
        await settle(
          job,
          dead ? 'dead' : 'retry_wait',
          error: error,
          attempt: n,
          next: dead ? null : s.now + backoffMs[n - 1],
        );
        return dead ? 'dead' : 'retry';
      });
}
