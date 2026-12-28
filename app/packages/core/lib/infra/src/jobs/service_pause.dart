// 识别服务（逐卡识别、全天整理、人物资料共用的模型服务）的暂停标记。由原 pipeline/queue.dart 拆出，键与写法不变。
import 'dart:convert';

import '../db/store.dart';

/// 服务被暂停（密钥错误、余额不足、被拦截）时写在 settings 里的键；存在即不领取依赖这个服务的任务。
const pausedSetting = 'service_paused:extract';

Future<bool> servicePaused(Store s) async => (await s.q(
  'SELECT 1 FROM settings WHERE name=?',
  [pausedSetting],
)).isNotEmpty;

/// 写暂停标记（覆盖旧的）。在调用方的事务里。
Future<void> markServicePaused(Store s, String errorClass) => s.x(
  "INSERT INTO settings (name, value_json) VALUES (?, ?) ON CONFLICT(name) DO UPDATE SET value_json=excluded.value_json",
  [
    pausedSetting,
    jsonEncode({'error_class': errorClass, 'at_utc_ms': s.now}),
  ],
);

/// 凭据或服务恢复后：把因凭据 / 认证 / 欠费 / 被拦截而等依赖的 [kinds] 任务放回队列。返回唤醒的个数。在调用方的事务里。
Future<int> wakeCredentialWaits(Store s, List<String> kinds) => s.x(
  "UPDATE processing_jobs SET state='queued',last_error_class=NULL WHERE kind IN (${List.filled(kinds.length, '?').join(',')}) "
  "AND state='waiting_dependency' AND last_error_class IN ('credentials','auth','paymentRequired','blockedUserAgent')",
  kinds,
);

/// 服务设置改了（换模型、修好服务）之后：[kinds] 里退避中的任务马上再试；因服务出错收场（dead）的改成取消，
/// 让它们按各自的正常规则重新排（不用等几个小时的退避，也不用一天天去点"重试"；2026-12-12）。在调用方的事务里。
Future<void> reviveServiceJobs(Store s, List<String> kinds) async {
  final ks = List.filled(kinds.length, '?').join(',');
  await s.x("UPDATE processing_jobs SET next_attempt_utc_ms=? WHERE kind IN ($ks) AND state='retry_wait'", [s.now, ...kinds]);
  await s.x(
    "UPDATE processing_jobs SET state='cancelled', last_error_class='service_resumed' WHERE kind IN ($ks) AND state='dead' "
    "AND last_error_class IN ('unavailable','modelUnavailable','badRequest','network','timeout','rateLimited','badResponse')",
    kinds,
  );
}

/// 断过网、又通了（docs/progress-plan.md §3）：[kinds] 里因为断网在等的马上接着做，断网期间那几次不算失败次数。返回几件。在调用方的事务里。
Future<int> resumeAfterNetwork(Store s, List<String> kinds) => s.x(
      "UPDATE processing_jobs SET next_attempt_utc_ms=?, attempt=0 WHERE kind IN (${List.filled(kinds.length, '?').join(',')}) AND state='retry_wait' AND last_error_class='network'",
      [s.now, ...kinds],
    );

/// 用户点"现在重试"：[kinds] 里退避中的马上再试（在等 [except] 这些的不动），放弃了的改成取消，按各自的规则重新排。在调用方的事务里。
Future<void> retryJobsNow(Store s, List<String> kinds, {required List<String> except}) async {
  final ks = List.filled(kinds.length, '?').join(','), xs = List.filled(except.length, '?').join(',');
  await s.x("UPDATE processing_jobs SET next_attempt_utc_ms=? WHERE kind IN ($ks) AND state='retry_wait' AND COALESCE(last_error_class,'') NOT IN ($xs)",
      [s.now, ...kinds, ...except]);
  await s.x("UPDATE processing_jobs SET state='cancelled', last_error_class='user_retry' WHERE kind IN ($ks) AND state='dead'", kinds);
}

/// 去掉暂停标记。在调用方的事务里。
Future<void> clearServicePause(Store s) => s.x('DELETE FROM settings WHERE name=?', [pausedSetting]);
