import 'dart:convert';

import '../ai/person_decider.dart';
import '../../../infra/src/db/store.dart';
import '../../../infra/src/commands/command_log.dart';
import '../../../infra/src/calibration/calibration.dart';

/// 只有用户确认后才入样：不一致仅记纠正，一致才按 1/20 确定性抽检。
/// 确认命令记录全部 calibrationIds，撤销同时撤回纠正与抽检。
Future<void> recordPersonCalibration(
  Store s, {
  required String commandId,
  required String cardId,
  required String pendingKey,
  required Row hint,
  required String? personId,
  required bool notAPerson,
}) async {
  final consistent = hint['kind'] == 'preselect'
      ? !notAPerson && personId == hint['person_id']
      : notAPerson;
  final audited = shouldAuditCalibration(
    cardId,
    pendingKey,
    'person_resolve',
    hint['observation_id'] as String,
  );
  if (consistent && !audited) return;
  final predicted = jsonEncode({
    'pending': pendingKey,
    'person': hint['person_id'],
    'choice': hint['choice'],
    'context': hint['context_hash'],
  });
  final ids = <String>[];
  Future<void> write(String kind, String? label) async {
    final id = s.newId();
    ids.add(id);
    await insertCalibrationExample(
      s,
      id: id,
      task: 'person_resolve',
      kind: kind,
      cardId: cardId,
      configHash: calibrationConfigHash(personResolutionVersion),
      model: hint['model'],
      modelChoice: predicted,
      probability: hint['p'],
      confidence: hint['confidence'],
      label: label,
    );
  }

  if (!consistent) {
    await write(
      'correction',
      jsonEncode({
        'person': personId,
        'choice': notAPerson ? 'notAPerson' : 'person',
      }),
    );
  }
  if (consistent && audited) await write('random_audit', null);
  final args = (jsonDecode(
    (await s.q('SELECT args_json FROM command_log WHERE id=?', [
          commandId,
        ])).single['args_json']
        as String,
  ) as Map).cast<String, Object?>();
  await CommandJournal(s).updateArgs(commandId, {
    ...args,
    'calibrationIds': [...?args['calibrationIds'] as List?, ...ids],
  });
}
