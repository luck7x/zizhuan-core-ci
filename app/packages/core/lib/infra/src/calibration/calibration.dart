// 模型判断的校准样例（calibration_examples）：存储、确定性抽检、统计。哪些判断入样、怎样算对由业务模块定（人物、事件线）。
// 由原 commands/calibration.dart 拆出（architecture §4.1），SQL 与哈希不变。
import 'dart:convert';

import 'package:crypto/crypto.dart';

import '../db/store.dart';

typedef CalibrationBucket = ({String task, String? model, String configHash, int samples, int audits, double? accuracy});

class CalibrationStats {
  const CalibrationStats({required this.corrections, required this.audits, required this.buckets});
  final int corrections, audits;
  int get total => corrections + audits;
  final List<CalibrationBucket> buckets;
}

Future<CalibrationStats> readCalibrationStats(Store s) => s.tx(() async {
  final rows = await s.q("SELECT task,model,config_hash,COUNT(*) AS samples, "
      "SUM(CASE WHEN sample_kind='correction' THEN 1 ELSE 0 END) AS corrections, "
      "SUM(CASE WHEN sample_kind='random_audit' THEN 1 ELSE 0 END) AS audits, "
      "SUM(CASE WHEN sample_kind='random_audit' AND user_label IS NULL THEN 1 ELSE 0 END) AS correct "
      'FROM calibration_examples WHERE card_id IS NULL OR EXISTS(SELECT 1 FROM cards c WHERE c.id=calibration_examples.card_id AND c.deleted_utc_ms IS NULL) '
      'GROUP BY task,model,config_hash ORDER BY samples DESC,task,model,config_hash');
  var corrections = 0, audits = 0;
  final buckets = <CalibrationBucket>[];
  for (final row in rows) {
    final sampled = row['audits'] as int;
    corrections += row['corrections'] as int;
    audits += sampled;
    buckets.add((task: row['task'] as String, model: row['model'] as String?, configHash: row['config_hash'] as String,
        samples: row['samples'] as int, audits: sampled, accuracy: sampled == 0 ? null : (row['correct'] as int) / sampled));
  }
  return CalibrationStats(corrections: corrections, audits: audits, buckets: List.unmodifiable(buckets));
});

String calibrationConfigHash(String version) => sha256.convert(utf8.encode(jsonEncode(['@cf/cloudflare/clef',version]))).toString();

/// 确定性抽检：同一判断（卡片、目标、任务、来源轮次）总是同一结果，约 1/20 入样。
bool shouldAuditCalibration(String cardId, String eventKey, String task, String sourceRunId) =>
    sha256.convert(utf8.encode('$cardId|$eventKey|$task|$sourceRunId')).bytes.first % 20 == 0;

/// 写一条样例。[kind] 是 'correction'（用户纠正）或 'random_audit'（抽检，[label] 为空表示判断正确）。在调用方的事务里。
Future<void> insertCalibrationExample(Store s, {required String id, required String task, required String kind,
    required String? cardId, required String configHash, required Object? model, required String modelChoice,
    required Object? probability, required Object? confidence, required String? label}) =>
    s.x('INSERT INTO calibration_examples (id,task,sample_kind,card_id,config_hash,model,model_choice,model_p,model_confidence,user_label,at_utc_ms) '
        'VALUES (?,?,?,?,?,?,?,?,?,?,?)',
        [id, task, kind, cardId, configHash, model, modelChoice, probability, confidence, label, s.now]);

/// 撤销纠正时删掉它记下的样例。
Future<void> deleteCalibrationExample(Store s, String id) => s.x('DELETE FROM calibration_examples WHERE id=?', [id]);

/// 按业务重新判断后改一条抽检的结论（null = 判断正确）。
Future<void> setCalibrationLabel(Store s, String id, String? label) =>
    s.x('UPDATE calibration_examples SET user_label=? WHERE id=?', [label, id]);
