// 命令日志（06 §3.1）：记录命令、命令拒绝、人工行的来源与撤回。这些工具在调用方的命令事务内使用，不自行提交。
// 哪些业务行可由命令创建 / 撤回见 commandOwnedTables；业务行的含义由各归属模块定。
import 'dart:convert';

import '../db/store.dart';

const commandOwnedTables = ['card_person_overrides', 'person_aliases', 'rejection_rules', 'user_relations',
  'person_fields', 'person_groups', 'person_group_members', 'day_scene_overrides', 'person_tags', 'person_notes',
  'person_chats', 'person_chat_turns', 'person_chat_notes', 'chapters', 'pair_words'];

void checkCommandTable(String table) {
  if (!commandOwnedTables.contains(table)) throw ArgumentError.value(table, 'table');
}

/// 命令被拒绝（不写任何东西）；界面按 [reason] 提示。
class CommandRejected implements Exception {
  CommandRejected(this.reason);
  final String
  reason; // revision_conflict / deleted / not_found / empty / future
  @override
  String toString() => 'CommandRejected($reason)';
}

String commandRowKey(String table) => table == 'user_relations' ? 'relation_key' : 'id';

class CommandJournal {
  CommandJournal(this.s);
  final Store s;

  Future<String> record(String kind, {String? cardId, int? expectedRevision, Map<String, Object?> args = const {}}) async {
    final id = s.newId();
    await s.x('INSERT INTO command_log (id, kind, card_id, args_json, expected_revision, created_utc_ms) VALUES (?, ?, ?, ?, ?, ?)',
        [id, kind, cardId, jsonEncode(args), expectedRevision, s.now]);
    return id;
  }

  Future<void> updateArgs(String id, Map<String, Object?> args) => s.x('UPDATE command_log SET args_json=? WHERE id=?', [jsonEncode(args), id]);

  /// 把命令 [id] 记为已被 [undoId] 撤销。
  Future<void> markUndone(String id, String undoId) => s.x('UPDATE command_log SET undone_utc_ms=?, undone_by_command_id=? WHERE id=?', [s.now, undoId, id]);

  /// 新建人工行自动带上命令来源。表名限于支持撤销的人工表，字段名来自代码。
  Future<void> insertOwned(String table, String commandId, Map<String, Object?> values) async {
    checkCommandTable(table);
    final fields = {...values, 'origin_command_id': commandId};
    await s.x('INSERT INTO $table (${fields.keys.join(', ')}) VALUES (${List.filled(fields.length, '?').join(', ')})', fields.values.toList());
  }

  Future<void> revoke(String table, String rowId, String byCommandId) async {
    checkCommandTable(table);
    final change = table == 'user_relations' ? "state='revoked', revoked_by_command_id=?" : 'revoked_utc_ms=?, revoked_by_command_id=?';
    final active = table == 'user_relations' ? "state='active'" : 'revoked_utc_ms IS NULL';
    await s.x('UPDATE $table SET $change WHERE ${commandRowKey(table)}=? AND $active',
        [if (table != 'user_relations') s.now, byCommandId, rowId]);
  }
}
