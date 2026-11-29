// 人物纠正（人工层，docs/people-plan.md §3、S2）的读写入口。表 card_person_overrides 归 people；
// legacy 的纠正命令、AI 编辑框、撤销、切段快照经这里写，不直接写表。行的写法与原来 user_overrides 里的三种人物覆盖完全相同。
import 'dart:convert';

import '../../../base/src/text/text_mapping.dart';
import '../../../infra/src/commands/command_log.dart';
import '../../../infra/src/db/store.dart';

const personOverrideTable = 'card_person_overrides';
const personOverrideKinds = {'person_binding', 'mention', 'mention_add'};

/// 在命令 [commandId] 里写一条人物纠正。签名写法：person_binding 用 `pending:<键>`；mention 用 `alias:` / `person:` / `add:`；
/// mention_add 用 `person:<id>` 且 operation=add。[eventKey] 是创建时的事件键提示（锚点落不到唯一一段时按它找回）。
Future<void> insertPersonOverride(Store s, String commandId, {required String cardId, required int baseRevision, required String kind,
    String? eventKey, required String signature, required TextAnchor anchor, required String operation, Map<Object?, Object?>? value}) {
  if (!personOverrideKinds.contains(kind) ||
      (kind == 'person_binding' && !signature.startsWith('pending:')) ||
      (kind == 'mention_add' && (!signature.startsWith('person:') || operation != 'add')) ||
      (kind == 'mention' && !const {'set', 'delete', 'reset'}.contains(operation))) {
    throw ArgumentError('人物纠正的种类、签名与操作不匹配：$kind $signature $operation');
  }
  return CommandJournal(s).insertOwned(personOverrideTable, commandId, {
    'id': s.newId(), 'card_id': cardId, 'base_revision': baseRevision, 'target_kind': kind, 'event_key': eventKey,
    'target_signature': signature, 'anchor_start': anchor.start, 'anchor_end': anchor.end, 'anchor_text': anchor.text,
    'anchor_before': anchor.before, 'anchor_after': anchor.after, 'operation': operation,
    'value_json': const {'delete', 'reset'}.contains(operation) ? null : jsonEncode(value ?? const {}), 'created_utc_ms': s.now,
  });
}

/// 本卡未作废的人物纠正的状态（拆分 / 合并切段前的快照）。
Future<List<Row>> personOverrideStates(Store s, String cardId) =>
    s.q('SELECT id, remap_state FROM card_person_overrides WHERE card_id=? AND revoked_utc_ms IS NULL', [cardId]);

/// 按 id 还原状态（撤销切段）。旧快照（v7 之前）里人物纠正记在 user_overrides 的状态里，搬家时 id 不变，所以两种快照都按 id 还原。
Future<void> restorePersonOverrideStates(Store s, Iterable<Map> states) async {
  for (final r in states) {
    await s.x('UPDATE card_person_overrides SET remap_state=? WHERE id=? AND revoked_utc_ms IS NULL', [r['remap_state'], r['id']]);
  }
}

/// 改正文：带锚点的人物纠正按位置搬到新正文，片段变了的进 needs_review（原 legacy `_remapAnchors` 里对这三种覆盖做的事）。
Future<void> remapPersonOverrides(Store s, String cardId, TextMapping m) async {
  for (final r in await s.q(
    'SELECT id, anchor_start, anchor_end, anchor_text, anchor_before, anchor_after FROM card_person_overrides '
    "WHERE card_id=? AND revoked_utc_ms IS NULL AND anchor_start IS NOT NULL AND remap_state IN ('ok','remapped')",
    [cardId],
  )) {
    final a = m.remap(TextAnchor(r['anchor_start'] as int, r['anchor_end'] as int, r['anchor_text'] as String,
        r['anchor_before'] as String, r['anchor_after'] as String));
    if (a == null) {
      await s.x("UPDATE card_person_overrides SET remap_state='needs_review' WHERE id=?", [r['id']]);
    } else {
      await s.x("UPDATE card_person_overrides SET remap_state='remapped', anchor_start=?, anchor_end=?, anchor_before=?, anchor_after=? WHERE id=?",
          [a.start, a.end, a.before, a.after, r['id']]);
    }
  }
}
