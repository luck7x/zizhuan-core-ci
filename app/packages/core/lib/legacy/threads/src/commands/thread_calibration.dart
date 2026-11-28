// 事件线判断（thread_link / thread_kind）的校准：随机抽检、按人工归属重判抽检结论。样例存储与统计在 infra/src/calibration。
import 'dart:convert';

import '../../../../infra/src/calibration/calibration.dart';
import '../../../../infra/src/db/store.dart';
import '../pipeline/thread_context.dart' show foldManualThreadLinks, readManualThreadLinks;

typedef CalibrationDecision = ({String task, String eventKey, String? threadId, String choice, double? probability, double? confidence});

String calibrationModelChoice(String eventKey, String? threadId, String choice) => jsonEncode({'event': eventKey, 'thread': threadId, 'choice': choice});

Iterable<Row> calibrationScopesForOverrides(Iterable<Row> overrides) sync* {
  for(final o in overrides) {
    if(o['target_kind']!='thread_link'||o['event_key'] is! String||o['thread_id'] is! String)continue;
    final choice=calibrationModelChoice(o['event_key'] as String,o['thread_id'] as String,'linked');
    yield {'card_id':o['card_id'],'task':'thread_link','model_choice':choice};
    yield {'card_id':o['card_id'],'task':'thread_kind','model_choice':choice};
  }
}

// CASE 防止旧的非 JSON model_choice 被 json_extract 解析；旧行不迁移。
const _target = "CASE WHEN json_valid(model_choice) THEN json_extract(model_choice,'\$.event') END=? "
    "AND CASE WHEN json_valid(model_choice) THEN json_extract(model_choice,'\$.thread') END IS ?";

Future<bool> _hasCorrection(Store s, String cardId, String task, String event, String? thread) async =>
    (await s.q("SELECT 1 FROM calibration_examples WHERE sample_kind='correction' AND card_id=? AND task=? AND $_target LIMIT 1",
        [cardId, task, event, thread])).isNotEmpty;

/// 在 resolve 的来源/上下文守卫通过后、同一发布事务内调用；只传实际完成的 clef 判断。
Future<void> writeRandomCalibrationAudits(Store s, {required String cardId, required String sourceRunId,
    required String configHash, required List<CalibrationDecision> decisions}) async {
  for (final d in decisions) {
    if (!shouldAuditCalibration(cardId, d.eventKey, d.task, sourceRunId)) continue;
    if (await _hasCorrection(s, cardId, d.task, d.eventKey, d.threadId)) continue; // 只抽尚未纠正的判断
    final choice = calibrationModelChoice(d.eventKey, d.threadId, d.choice);
    final old = await s.q("SELECT 1 FROM calibration_examples WHERE sample_kind='random_audit' AND card_id=? AND task=? AND model_choice=? LIMIT 1",
        [cardId, d.task, choice]);
    if (old.isNotEmpty) continue;
    await insertCalibrationExample(s, id: s.newId(), task: d.task, kind: 'random_audit', cardId: cardId, configHash: configHash,
        model: '@cf/cloudflare/clef', modelChoice: choice, probability: d.probability, confidence: d.confidence, label: null);
  }
}

/// 新增/撤销覆盖后，按当前人工值重算同目标抽检；与用户值一致的历史判断保持正确。
Future<void> refreshCalibrationAuditLabels(Store s, Iterable<Row> corrections) async {
  final seen = <String>{};
  for (final row in corrections) {
    Map? choice;
    final encoded=row['model_choice'];
    if(encoded is! String)continue;
    try {
      final decoded = jsonDecode(encoded);
      if (decoded is Map) choice = decoded;
    } on FormatException { continue; }
    if (choice == null || choice['event'] is! String || (choice['thread'] != null && choice['thread'] is! String)) continue;
    final card = row['card_id'] as String?, task = row['task'] as String;
    if (card == null) continue;
    final event = choice['event'] as String, thread = choice['thread'] as String?;
    if (!seen.add(jsonEncode([card,task,event,task=='thread_kind'?thread:null]))) continue;
    final manual=foldManualThreadLinks(await readManualThreadLinks(s,card));
    final audits=await s.q("SELECT * FROM calibration_examples WHERE sample_kind='random_audit' AND card_id=? AND task=? "
      "AND CASE WHEN json_valid(model_choice) THEN json_extract(model_choice,'\$.event') END=?",[card,task,event]);
    final linked=manual.entries.where((m)=>m.key.$1==event && m.value['state']=='linked').firstOrNull;
    for(final audit in audits) {
      final prediction=(jsonDecode(audit['model_choice'] as String) as Map);
      final predictedThread=prediction['thread'] as String?,predicted=prediction['choice'];
      var wrong=false;
      if(task=='thread_kind') {
        if(predictedThread!=thread)continue;
        final desired=manual[(event,thread)]?['kind'];
        wrong=desired!=null && predicted!=desired;
      } else if(task=='thread_link') {
        if(linked!=null) {
          wrong=predictedThread!=linked.key.$2 || predicted!='linked';
        } else {
          wrong=predicted!='none' && manual[(event,predictedThread)]?['state']=='rejected';
        }
      }
      final label=wrong?'wrong':null;
      if(audit['user_label']!=label) await setCalibrationLabel(s,audit['id'] as String,label);
    }
  }
}
