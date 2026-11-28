// 逐卡识别（analyze_card）的任务队列（06 §8.1、§8.3）：领取、续租、检查点、重试与终态。租约、退避、服务暂停标记用 infra/src/jobs 的通用件。
// 不变量：run_id 非空的任务进入终态（done / dead / cancelled）的同一事务里，它的 run 写入结局。
import 'dart:convert';

import 'package:crypto/crypto.dart';

import '../../../../infra/src/ai/model_config.dart';
import '../domain/time_rules.dart' show timeRulesVersion;
import '../ai/model_extractor.dart' show extractionConfigHash;
import '../../../../infra/src/db/store.dart';
import '../../../../infra/src/jobs/job_queue.dart' show leaseMs, backoffMs;
import '../../../../infra/src/jobs/service_pause.dart';

String _sha(String text) => sha256.convert(utf8.encode(text)).toString();

/// 一次领取到的 analyze_card 任务。[token] 是本次执行的凭证：失去它就不得再写任何东西。
class Job {
  Job(Row r, this.token)
    : id = r['id'] as String,
      cardId = r['subject_id'] as String,
      revision = r['target_revision'] as int,
      generation = r['generation'] as int,
      runId = r['run_id'] as String,
      attempt = r['attempt'] as int,
      repairUsed = r['repair_used'] == 1;
  final String id, cardId, runId, token;
  final int revision, generation, attempt;
  final bool repairUsed;
}

class JobQueue {
  JobQueue(this.s);
  final Store s;

  /// 取消某张卡全部未结束的任务，并把它们的 run 置 superseded。必须在调用方的事务里。
  Future<void> cancelForCard(String cardId) async {
    final jobs = await s.xr(
      "UPDATE processing_jobs SET state='cancelled', lease_token=NULL, lease_until_utc_ms=NULL, finished_utc_ms=?1 "
      "WHERE subject_id=?2 AND kind IN ('analyze_card','resolve_threads','resolve_people') "
      "AND state IN ('queued','running','retry_wait','waiting_dependency') RETURNING run_id",
      [s.now, cardId],
    );
    for (final j in jobs) {
      if (j['run_id'] != null) {
        await _closeRun(j['run_id'] as String, 'superseded');
      }
    }
  }

  Future<void> _closeRun(String runId, String outcome) => s.x(
    'UPDATE analysis_runs SET outcome=?1, finished_utc_ms=?2 WHERE id=?3 AND outcome IS NULL',
    [outcome, s.now, runId],
  );

  /// 给卡片当前的 revision / generation 排一个识别任务（先取消旧的）。必须在调用方的事务里。
  Future<void> enqueueAnalyze(String cardId) async {
    await cancelForCard(cardId);
    final c = (await s.q(
      'SELECT revision, analysis_generation AS g FROM cards WHERE id=?',
      [cardId],
    )).single;
    final settings = await s.q('SELECT value_json FROM settings WHERE name=?', [
      ModelConfig.settingName,
    ]);
    final config = settings.isEmpty
        ? ModelConfig.defaults
        : ModelConfig.fromJson(
            (jsonDecode(settings.single['value_json'] as String) as Map)
                .cast<String, Object?>(),
          );
    await s.x(
      "INSERT INTO processing_jobs (id, kind, subject_id, target_revision, generation, idempotency_key, state, created_utc_ms, config_hash) "
      "VALUES (?, 'analyze_card', ?, ?, ?, ?, 'queued', ?, ?)",
      [
        s.newId(),
        cardId,
        c['revision'],
        c['g'],
        'analyze:$cardId:${c['revision']}:${c['g']}',
        s.now,
        extractionConfigHash(config),
      ],
    );
  }

  Future<bool> get paused => servicePaused(s);

  /// 领取一个任务（单条 UPDATE…RETURNING）。首次领取时创建 run；重试与租约过期接管复用同一个 run。
  Future<Job?> claim() => s.tx(() async {
    if (await paused) return null;
    final token = s.newId();
    final rows = await s.xr(
      '''
          UPDATE processing_jobs
             SET state='running', lease_token=?1, lease_until_utc_ms=?2 + $leaseMs
           WHERE id = (SELECT id FROM processing_jobs
                        WHERE kind='analyze_card'
                          AND (state='queued' OR (state='retry_wait' AND next_attempt_utc_ms <= ?2) OR (state='running' AND lease_until_utc_ms < ?2))
                        ORDER BY created_utc_ms, id LIMIT 1)
          RETURNING *''',
      [token, s.now],
    );
    if (rows.isEmpty) return null;
    final j = Map.of(rows.single);
    if (j['run_id'] == null) {
      final c = (await s.q('SELECT content FROM cards WHERE id=?', [
        j['subject_id'],
      ])).single;
      j['run_id'] = s.newId();
      await s.x(
        "INSERT INTO analysis_runs (id, card_id, card_revision, generation, config_hash, content_sha256, schema_version, time_rules_version, stages_json, started_utc_ms) "
        "VALUES (?, ?, ?, ?, ?, ?, 'v3', ?, '{}', ?)",
        [
          j['run_id'],
          j['subject_id'],
          j['target_revision'],
          j['generation'],
          j['config_hash'] ?? '',
          _sha(c['content'] as String),
          timeRulesVersion,
          s.now,
        ],
      );
      await s.x('UPDATE processing_jobs SET run_id=? WHERE id=?', [
        j['run_id'],
        j['id'],
      ]);
    }
    await s.x(
      "UPDATE cards SET analysis_state='running' WHERE id=? AND deleted_utc_ms IS NULL AND analysis_state IN ('queued','failed','paused')",
      [j['subject_id']],
    );
    return Job(j, token);
  });

  /// 令牌仍有效（是自己的、没过期）时才返回 true。所有写操作前在同一事务里调用。
  Future<bool> holds(Job j) async => (await s.q(
    'SELECT 1 FROM processing_jobs WHERE id=? AND lease_token=? AND lease_until_utc_ms >= ?',
    [j.id, j.token, s.now],
  )).isNotEmpty;

  /// 续租（每 20 秒）。false = 已失去令牌，立即放弃本次执行。
  Future<bool> renew(Job j) async =>
      await s.x(
        'UPDATE processing_jobs SET lease_until_utc_ms=?1 + $leaseMs WHERE id=?2 AND lease_token=?3 AND lease_until_utc_ms >= ?1',
        [s.now, j.id, j.token],
      ) ==
      1;

  /// 阶段检查点：写 run_outputs 并推进任务的 stage（同一事务、校验令牌）。false = 已失去令牌，什么都没写。
  Future<bool> checkpoint(
    Job j,
    String stage,
    Object? payload, [
    List<String> dropped = const [],
  ]) => s.tx(() async {
    if (!await holds(j)) return false;
    await s.x(
      'INSERT INTO run_outputs (run_id, stage, payload_json, dropped_items_json) VALUES (?, ?, ?, ?)',
      [j.runId, stage, jsonEncode(payload), jsonEncode(dropped)],
    );
    await s.x('UPDATE processing_jobs SET stage=? WHERE id=?', [stage, j.id]);
    return true;
  });

  /// 结构修复只有一次机会：**发出修复请求之前**先落库。false = 已失去令牌。
  Future<bool> markRepairUsed(Job j) async =>
      await s.x(
        'UPDATE processing_jobs SET repair_used=1 WHERE id=?1 AND lease_token=?2 AND lease_until_utc_ms >= ?3',
        [j.id, j.token, s.now],
      ) ==
      1;

  /// 失败处理。可重试的（超时、断网、5xx、429、发布回滚）：记入失败次数，退避后再试，累计第 6 次 → dead；
  /// [failures] = 这一轮里实际失败了几次请求（立即重试也失败时是 2）。[permanent]（请求本身不被接受）：直接 dead。
  /// dead 时 run 置 failed、卡片 failed。返回 'retry' / 'dead'；已失去令牌 → 'lost'（什么都没写）。
  Future<String> fail(
    Job j,
    String errorClass, {
    bool permanent = false,
    int failures = 1,
  }) => s.tx(() async {
    if (!await holds(j)) return 'lost';
    final n =
        ((await s.q('SELECT attempt FROM processing_jobs WHERE id=?', [
              j.id,
            ])).single['attempt']
            as int) +
        failures;
    if (permanent || n > backoffMs.length) {
      await s.x(
        "UPDATE processing_jobs SET state='dead', attempt=?, lease_token=NULL, lease_until_utc_ms=NULL, last_error_class=?, finished_utc_ms=? WHERE id=?",
        [n, errorClass, s.now, j.id],
      );
      await _closeRun(j.runId, 'failed');
      await s.x(
        "UPDATE cards SET analysis_state='failed' WHERE id=? AND revision=? AND analysis_generation=?",
        [j.cardId, j.revision, j.generation],
      );
      return 'dead';
    }
    await s.x(
      "UPDATE processing_jobs SET state='retry_wait', attempt=?, lease_token=NULL, lease_until_utc_ms=NULL, last_error_class=?, next_attempt_utc_ms=? WHERE id=?",
      [n, errorClass, s.now + backoffMs[n - 1], j.id],
    );
    return 'retry';
  });

  /// 密钥错误、余额不足、被拦截：不计入失败次数；任务放回队列，暂停整个抽取服务，等用户处理后 [resume]。
  /// 先校验令牌：失去令牌的旧执行者什么都不能写，包括暂停标记。false = 已失去令牌。
  Future<bool> pauseService(Job j, String errorClass) => s.tx(() async {
    if (!await holds(j)) return false;
    await markServicePaused(s, errorClass);
    await s.x(
      "UPDATE processing_jobs SET state='queued', lease_token=NULL, lease_until_utc_ms=NULL, last_error_class=? WHERE id=?",
      [errorClass, j.id],
    );
    await s.x(
      "UPDATE cards SET analysis_state='paused' WHERE id=? AND revision=? AND analysis_generation=?",
      [j.cardId, j.revision, j.generation],
    );
    return true;
  });

  Future<void> resume() => s.tx(() async {
    await clearServicePause(s);
    // 保存识别密钥时无需 Cloudflare 凭据；人物资料、全天整理任务独立恢复，关闭自动识别的卡片仍保持 paused。
    await s.x(
      "UPDATE processing_jobs SET state='queued',last_error_class=NULL WHERE kind IN ('person_info','day_summary') AND state='waiting_dependency' "
      "AND last_error_class IN ('credentials','auth','paymentRequired','blockedUserAgent')",
    );
  });

  /// 卡片已失效（被删除、revision 或 generation 变了）：令牌还是自己的 → 任务转 cancelled、run 置 superseded；
  /// 否则（已被取消或接管）什么都不写。在调用方的事务里。只是租约过期不走这里——那种情况保留 run 与检查点等待重新领取。
  Future<void> supersede(Job j) async {
    final mine = await s.x(
      "UPDATE processing_jobs SET state='cancelled', lease_token=NULL, lease_until_utc_ms=NULL, finished_utc_ms=? WHERE id=? AND lease_token=?",
      [s.now, j.id, j.token],
    );
    if (mine == 1) await _closeRun(j.runId, 'superseded');
  }

  /// 发布成功后的收尾。在发布事务里。
  Future<void> finish(Job j, String outcome) async {
    final n = await s.x(
      "UPDATE processing_jobs SET state='done', stage='publish', lease_token=NULL, lease_until_utc_ms=NULL, finished_utc_ms=? WHERE id=? AND lease_token=?",
      [s.now, j.id, j.token],
    );
    if (n != 1) {
      throw StateError(
        'finish：任务 ${j.id} 的令牌已不属于本执行者',
      ); // 守卫已查过，这里是纵深防护；抛错让发布回滚
    }
    await _closeRun(j.runId, outcome);
  }
}
