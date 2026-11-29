// v6 → v7（docs/people-plan.md §3 迁移第 1 条）：三种人物覆盖从 user_overrides 原样搬到 card_person_overrides。冻结的 SQL，不调用业务代码。
// 全部行（有效与已作废）都搬，保留 id（add:<覆盖 id> 签名继续有效）、签名、操作、值、作废链、命令两列与 remap_state。
// 自己锚点不全的旧行用当时事件身份的锚点补：身份 active 且锚点版本等于覆盖的 base_revision 才照原状态，否则进 needs_review；
// 找不到身份的进 orphaned、锚点留空。
import 'package:drift/drift.dart';

const _own = 'o.anchor_start IS NOT NULL AND o.anchor_end IS NOT NULL AND o.anchor_text IS NOT NULL AND o.anchor_before IS NOT NULL '
    'AND o.anchor_after IS NOT NULL';

String _anchor(String column) => 'CASE WHEN $_own THEN o.$column ELSE i.$column END';

Future<void> movePersonOverridesV7(GeneratedDatabase db) async {
  await db.customStatement(
    'INSERT INTO card_person_overrides (id, card_id, base_revision, target_kind, event_key, anchor_start, anchor_end, anchor_text, '
    'anchor_before, anchor_after, target_signature, operation, value_json, remap_state, created_utc_ms, revoked_utc_ms, '
    'origin_command_id, revoked_by_command_id) '
    'SELECT o.id, o.card_id, o.base_revision, o.target_kind, o.event_key, '
    '${_anchor('anchor_start')}, ${_anchor('anchor_end')}, ${_anchor('anchor_text')}, ${_anchor('anchor_before')}, ${_anchor('anchor_after')}, '
    'o.target_signature, o.operation, o.value_json, '
    'CASE WHEN $_own THEN o.remap_state '
    "WHEN i.event_key IS NULL OR i.anchor_start IS NULL THEN 'orphaned' "
    "WHEN o.remap_state = 'orphaned' THEN 'orphaned' "
    "WHEN i.state = 'active' AND i.anchor_revision = o.base_revision THEN o.remap_state "
    "ELSE 'needs_review' END, "
    'o.created_utc_ms, o.revoked_utc_ms, o.origin_command_id, o.revoked_by_command_id '
    'FROM user_overrides o LEFT JOIN event_identities i ON i.event_key = o.event_key '
    "WHERE o.target_kind IN ('person_binding', 'mention', 'mention_add') ORDER BY o.rowid",
  );
  await db.customStatement("DELETE FROM user_overrides WHERE target_kind IN ('person_binding', 'mention', 'mention_add')");
}
