// 人物纠正（人工层，docs/people-plan.md §3、S2）的读写入口。表 card_person_overrides 归 people；
// 纠正命令、确认、撤销经这里写，不直接写表。行的写法与原来 user_overrides 里的三种人物覆盖完全相同。
import 'dart:convert';

import '../../../base/src/text/text_mapping.dart';
import '../../../infra/src/commands/command_log.dart';
import '../../../infra/src/db/confirmations.dart';
import '../../../infra/src/db/store.dart';
import '../domain/identity.dart';

const personOverrideTable = 'card_person_overrides';
const personOverrideKinds = {'person_binding', 'mention', 'mention_add'};

/// 在命令 [commandId] 里写一条人物纠正。签名写法：person_binding 用 `pending:<键>`；mention 用 `alias:` / `person:` / `add:`；
/// mention_add 用 `person:<id>` 且 operation=add。[eventKey] 是创建时的证据键提示（锚点落不到唯一一段时按它找回）。
/// 多段的老卡上，换人、改角色、删提及都只针对其中一段：标上 segment_local，换成整卡一段后不套用（extraction-retire-plan §7）。
Future<void> insertPersonOverride(Store s, String commandId, {required String cardId, required int baseRevision, required String kind,
    String? eventKey, required String signature, required TextAnchor anchor, required String operation, Map<Object?, Object?>? value}) async {
  if (!personOverrideKinds.contains(kind) ||
      (kind == 'person_binding' && !signature.startsWith('pending:')) ||
      (kind == 'mention_add' && (!signature.startsWith('person:') || operation != 'add')) ||
      (kind == 'mention' && !const {'set', 'delete', 'reset'}.contains(operation))) {
    throw ArgumentError('人物纠正的种类、签名与操作不匹配：$kind $signature $operation');
  }
  final local = kind == 'mention' && (await s.q('SELECT 1 FROM card_person_segments WHERE card_id=? AND segment>0 LIMIT 1', [cardId])).isNotEmpty;
  await CommandJournal(s).insertOwned(personOverrideTable, commandId, {
    'id': s.newId(), 'card_id': cardId, 'base_revision': baseRevision, 'target_kind': kind, 'event_key': eventKey,
    'target_signature': signature, 'anchor_start': anchor.start, 'anchor_end': anchor.end, 'anchor_text': anchor.text,
    'anchor_before': anchor.before, 'anchor_after': anchor.after, 'operation': operation,
    'value_json': const {'delete', 'reset'}.contains(operation) ? null : jsonEncode(value ?? const {}), 'created_utc_ms': s.now,
    'segment_local': local ? 1 : 0,
  });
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

/// AI 校对换掉了名字（proof/respell.dart）：锚点按位置搬（字可以变）。[renamed]（规范化的旧写法 → 新写法，旧写法在这张卡里已经没有了）：
/// 按写法找对象的纠正改认新写法；确认过的绑定靠待确认记录里的称呼延续（binding_continuation.dart），也跟着改。
/// 已作废的也一起搬：撤销会把它们恢复回来。
Future<void> movePersonOverrides(Store s, String cardId, TextMapping m, Map<String, String> renamed) async {
  for (final r in await s.q("SELECT id, anchor_start, anchor_end, anchor_text, anchor_before, anchor_after FROM card_person_overrides "
      "WHERE card_id=? AND anchor_start IS NOT NULL AND remap_state IN ('ok','remapped')", [cardId])) {
    final a = m.moved(TextAnchor(r['anchor_start'] as int, r['anchor_end'] as int, r['anchor_text'] as String, r['anchor_before'] as String, r['anchor_after'] as String));
    if (a == null) continue;
    await s.x('UPDATE card_person_overrides SET anchor_start=?, anchor_end=?, anchor_text=?, anchor_before=?, anchor_after=? WHERE id=?',
        [a.start, a.end, a.text, a.before, a.after, r['id']]);
  }
  for (final MapEntry(key: from, value: to) in renamed.entries) {
    final norm = normalizePersonText(to);
    await s.x("UPDATE card_person_overrides SET target_signature=? WHERE card_id=? AND target_kind='mention' AND target_signature=?", ['alias:$norm', cardId, 'alias:$from']);
    await respellHandledPersons(s, cardId, fromNorm: from, alias: to, aliasNorm: norm);
  }
}
