// 撤销里改 people 表的部分（撤销协议在 core/lib/undo，这里只改自己的表）。在撤销的事务里调用。
import '../../../infra/src/db/store.dart';
import 'person_overrides.dart';

/// 撤销"编辑人物资料"：命令记下的旧值逐项还原（args.oldFields）。
Future<void> restorePersonFields(Store s, Map<String, Object?> args) async {
  final old = (args['oldFields'] as Map).cast<String, Object?>();
  final fields = {for (final field in const ['display_name', 'palette_id', 'color_light_argb', 'color_dark_argb', 'met_on'])
    if (old.containsKey(field)) field: old[field]};
  if (fields.isEmpty) return;
  await s.x('UPDATE people SET ${fields.keys.map((f) => '$f=?').join(', ')} WHERE id=?', [...fields.values, args['personId']]);
}

/// 撤销"确认新人物"后清理这个人：没人引用就删掉，只剩本命令的已作废行引用就归档，后来被用过的原样保留。
/// 必须在受影响的卡重建之后调用：要看重建后还有没有引用。
Future<void> cleanUndonePerson(Store s, String personId, String origin) async {
  final person = await s.q('SELECT * FROM people WHERE id=?', [personId]);
  if (person.isEmpty) return;
  if (person.single['is_self'] == 1 || person.single['merged_into'] != null) return;
  var historicalReference = false;
  // JSON 引用与外键同样分类，已作废的 binding 也仍是历史引用。
  final jsonReferences = await s.q(
      'SELECT o.origin_command_id, o.revoked_utc_ms FROM $personOverrideTable o WHERE EXISTS ('
      "SELECT 1 FROM json_tree(CASE WHEN json_valid(o.value_json) THEN o.value_json END) j "
      "WHERE j.type='text' AND j.value=?)", [personId]);
  for (final row in jsonReferences) {
    if (row['revoked_utc_ms'] == null || row['origin_command_id'] != origin) return;
    historicalReference = true;
  }
  for (final table in await s.q("SELECT name FROM sqlite_master WHERE type='table' AND name NOT LIKE 'sqlite_%'")) {
    final name = table['name'] as String;
    if (_derived.contains(name)) continue; // AI 关系网与画像：派生数据，随时可重算，不算"被用过"
    for (final fk in await s.q('PRAGMA foreign_key_list("$name")')) {
      if (fk['table'] != 'people') continue;
      final column = fk['from'] as String;
      for (final row in await s.q('SELECT * FROM "$name" WHERE "$column"=?', [personId])) {
        final inactive = switch (name) {
          'person_aliases' => row['revoked_utc_ms'] != null,
          'person_fields' || 'person_group_members' || 'person_tags' || 'person_notes' || 'person_chats' || 'person_chat_turns' || 'person_chat_notes' =>
            row['revoked_utc_ms'] != null,
          'user_relations' => row['state'] == 'revoked',
          'merge_log' => row['undone_utc_ms'] != null,
          _ => false,
        };
        if (!inactive) return; // 后来被别的命令/卡片使用：原样保留，不归档
        if (row['origin_command_id'] != origin) return; // 其它命令留下的历史引用也保守保留人物原状
        historicalReference = true;
      }
    }
  }
  if (!historicalReference) {
    await s.x('DELETE FROM ai_relations WHERE a_person_id=?1 OR b_person_id=?1', [personId]);
    await s.x('DELETE FROM person_portraits WHERE person_id=?', [personId]);
    await s.x('DELETE FROM portrait_revocations WHERE person_id=?', [personId]);
    await s.x('DELETE FROM relation_beliefs WHERE a_person_id=?1 OR b_person_id=?1', [personId]);
    await s.x('DELETE FROM people WHERE id=?', [personId]);
  } else {
    // 07 §3：仅被本命令的已作废行引用，保留历史并归档。
    await s.x('UPDATE people SET archived_utc_ms=? WHERE id=?', [s.now, personId]);
  }
}

/// AI 关系网与画像的表（v22）：从卡片派生、可重算，撤销新建人物时不挡删除，删人前先清掉。
/// AI 的资料建议（v25 起确认新人物后很快就会有，docs/person-views-plan.md §2）同样不挡，删人时随外键一起删；名字校对的记录（v26）也一样。
const _derived = {'ai_relations', 'person_portraits', 'portrait_revocations', 'relation_beliefs', 'person_field_suggestions', 'card_fixes', 'heard_forms'};
