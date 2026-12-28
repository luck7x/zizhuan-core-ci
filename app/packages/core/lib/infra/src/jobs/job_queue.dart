// 通用任务队列（06 §8.1、§8.3）：按种类（kind）领取、续租、结算与退避重试。排什么任务、失败对业务意味着什么由各模块自己定。
// 由原 pipeline/queue.dart（租约、退避）与 pipeline/thread_jobs.dart、thread_resolver.dart（原 ThreadJobQueue、ThreadRunResult）拆出，SQL 不变（architecture §4.1）。
import '../db/store.dart';
import 'workers.dart' show JobScope;

const leaseMs = 60000;

/// 传输类错误的退避（06 §8.3）：第 n 次失败后等待；第 6 次失败 → dead。
/// `processing_jobs.attempt` 记的是**已发生的传输失败次数**（含同一轮里的立即重试），不是领取次数：被接管、重启续跑不消耗预算。
const backoffMs = [30000, 120000, 600000, 3600000, 21600000];

/// 执行一个任务的结果。
enum JobRunResult { done, waiting, retry, dead, superseded, lost }

/// 启动时调用一次（打开数据库后、启动执行器前）：上次进程留下的 running 任务，执行者已经不在了，放回队列续跑，
/// 不用等租约过期。所有种类都管。返回放回的个数。
Future<int> requeueInterruptedJobs(Store s) =>
    s.x("UPDATE processing_jobs SET state='queued', lease_token=NULL, lease_until_utc_ms=NULL WHERE state='running'");

/// 一种任务的队列。[claim] 领到的行带 lease_token；之后的写操作都先校验令牌。
class KindJobQueue {
  KindJobQueue(this.s, {required this.kind});
  final Store s;
  final String kind;

  /// 正在跑的任务是什么时候开始的（任务 id → 时刻）：给界面看"已经多久了"，只在内存里。
  static final startedMs = <String, int>{};

  Future<Row?> claim() async {
    final token = s.newId();
    final job = await s.tx(() async => (await s.xr(
      "UPDATE processing_jobs SET state='running',lease_token=?1,lease_until_utc_ms=?2+$leaseMs WHERE id=("
      "SELECT id FROM processing_jobs WHERE kind=?3 AND (state='queued' OR (state='retry_wait' AND next_attempt_utc_ms<=?2) "
      "OR (state='running' AND lease_until_utc_ms<?2)) ORDER BY created_utc_ms,rowid LIMIT 1) RETURNING *",
      [token, s.now, kind],
    )).firstOrNull);
    if (job != null) {
      startedMs[job['id'] as String] = s.now;
      JobScope.current?.claimed(job['id'] as String); // 领到了：看看还能不能再叫一个人手
    }
    return job;
  }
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
  }) {
    startedMs.remove(job['id']);
    return s.x(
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
  }

  /// 排一个新任务（调用方事务里）。同一 [idempotencyKey] 同时只能有一个活动任务（jobs_active_key 唯一索引）。
  /// 返回任务 id。
  Future<String> enqueue(String subjectId, {required String idempotencyKey, String? stage}) async {
    final id = s.newId();
    await s.x(
      "INSERT INTO processing_jobs (id,kind,subject_id,idempotency_key,state,stage,created_utc_ms) VALUES (?,?,?,?,'queued',?,?)",
      [id, kind, subjectId, idempotencyKey, stage, s.now],
    );
    return id;
  }

  /// 这一种类、这个对象的全部任务（新的在后）。
  Future<List<Row>> jobsFor(String subjectId) => s.q(
    'SELECT id,state,stage,attempt,repair_used,last_error_class,next_attempt_utc_ms,finished_utc_ms FROM processing_jobs '
    'WHERE kind=? AND subject_id=? ORDER BY created_utc_ms, rowid',
    [kind, subjectId],
  );

  /// 作废一个还没在跑的任务（排队、退避、等依赖）；在跑的不动，由执行者自己在发布时发现。
  Future<int> cancelWaiting(String jobId, {required String reason}) => s.x(
    "UPDATE processing_jobs SET state='cancelled',lease_token=NULL,lease_until_utc_ms=NULL,last_error_class=?,finished_utc_ms=? "
    "WHERE id=? AND state IN ('queued','retry_wait','waiting_dependency')",
    [reason, s.now, jobId],
  );

  /// 这些对象等着的、放弃了的任务都不要了，之后按新的来（在跑的让它跑完）。
  Future<int> forget(List<String> subjects, {required String reason}) async => subjects.isEmpty
      ? 0
      : s.x(
          "UPDATE processing_jobs SET state='cancelled',lease_token=NULL,lease_until_utc_ms=NULL,last_error_class=?,finished_utc_ms=? "
          "WHERE kind=? AND subject_id IN (${List.filled(subjects.length, '?').join(',')}) AND state IN ('queued','retry_wait','waiting_dependency','dead')",
          [reason, s.now, kind, ...subjects],
        );

  /// 退避中的任务提前到现在（用户点了"重试"）。
  Future<int> retryNow(String jobId) =>
      s.x("UPDATE processing_jobs SET next_attempt_utc_ms=? WHERE id=? AND state='retry_wait'", [s.now, jobId]);

  /// 结构返修只有一次机会：**发出返修请求之前**先落库（跨重试与重启不重置）。false = 已失去令牌或已用过。
  Future<bool> markRepairUsed(Row job) async =>
      await s.x(
        'UPDATE processing_jobs SET repair_used=1 WHERE id=? AND lease_token=? AND lease_until_utc_ms>=? AND repair_used=0',
        [job['id'], job['lease_token'], s.now],
      ) ==
      1;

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
