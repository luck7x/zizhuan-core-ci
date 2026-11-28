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

/// 去掉暂停标记。在调用方的事务里。
Future<void> clearServicePause(Store s) => s.x('DELETE FROM settings WHERE name=?', [pausedSetting]);
