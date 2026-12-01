// 06 §3.1：逆向人工层改动、重开被处理的待确认，最后统一重建；任何失败整笔回滚。
// 事件线已退役（docs/milestones-plan.md §7.3）：纯事件线命令拒绝撤销（retired）；混合命令只逆仍有效的部分——
// 事件线的人工覆盖、事件线种类的拒绝规则与校准样例不再恢复 / 作废，也不进依赖图。
import 'dart:convert';

import '../../../../infra/src/db/store.dart';
import '../../../../base/src/text/spans.dart';
import 'affected_cards.dart';
import '../../../../infra/src/commands/command_log.dart';
import '../../../../infra/src/calibration/calibration.dart';
import '../../../../people/src/commands/person_overrides.dart';

/// 退役的纯事件线命令（日志里保留历史，不再执行撤销）。
const retiredThreadCommands = {
  'createThread', 'editThread', 'archiveThread', 'linkThread', 'unlinkThread', 'linkThreadMany', 'setThreadStatus', 'markKey',
  'answerCheckin', 'confirmPossible', 'rejectPossible', 'answerStatusChange', 'acceptSuggestion', 'rejectSuggestion',
  'acceptInstantHint', 'dismissInstantHint',
};

/// 退役的副作用行：撤销时不再恢复 / 作废，也不进依赖图。
bool _retiredRow(String table, Row row) =>
    (table == 'user_overrides' && row['target_kind'] == 'thread_link') ||
    (table == 'rejection_rules' && const {'new_thread', 'thread_link'}.contains(row['kind']));

/// 同一条件写成 SQL（恢复 / 作废那一步用）。
String _liveRows(String table) => switch (table) {
      'user_overrides' => " AND target_kind<>'thread_link'",
      'rejection_rules' => " AND kind NOT IN ('new_thread','thread_link')",
      _ => '',
    };

Future<void> _rebuildAffected(Store s, AffectedCards affected) => affected.rebuild(s);

class UndoCommands {
  UndoCommands(this.s, {this.rebuild = _rebuildAffected});
  final Store s;

  /// 人工层恢复之后、清理新建的人物之前，重建受影响的卡。顺序不能换：清理要看重建后还有没有引用这个人。
  /// 现在只有第 5 步的对拍会传（按来源表重建）；E2 搬走撤销时换成它。
  final Future<void> Function(Store s, AffectedCards affected) rebuild;

  Future<String> undo(String commandId, {bool includeLater = false}) => s.tx(() async {
    final all = await s.q('SELECT rowid AS command_order, * FROM command_log ORDER BY rowid');
    final active = {for (final row in all) if (row['undone_utc_ms'] == null) row['id'] as String: row};
    final root = active[commandId];
    if (root == null) throw CommandRejected('stale');
    // 待定：undo 本身的撤销（redo）没有协议；本轮拒绝，避免只还原人工行却不还原命令状态。
    if (root['kind'] == 'undo') throw CommandRejected('stale');
    if (retiredThreadCommands.contains(root['kind'])) throw CommandRejected('retired');
    final edges = await _dependencies(active);
    final ids = <String>{commandId}, todo = <String>[commandId];
    while (todo.isNotEmpty) {
      for (final child in edges[todo.removeLast()] ?? const <String>{}) {
        if (ids.add(child)) todo.add(child);
      }
    }
    if (ids.length > 1 && !includeLater) throw CommandRejected('later_changes');
    final plan = [for (final id in ids) active[id]!]..sort((a, b) => (b['command_order'] as int).compareTo(a['command_order'] as int));
    final affected = AffectedCards(), newPeople = <({String id, String origin})>[];
    for (final command in plan) {
      if (command['kind'] == 'undo') throw CommandRejected('stale');
      if (retiredThreadCommands.contains(command['kind'])) throw CommandRejected('retired');
      final cardId = command['card_id'] as String?;
      if (cardId != null) {
        final cards = await s.q('SELECT revision, deleted_utc_ms FROM cards WHERE id=?', [cardId]);
        if (cards.isEmpty || cards.single['deleted_utc_ms'] != null ||
            (command['kind'] != 'deleteMilestone' && command['expected_revision'] != null && cards.single['revision'] != command['expected_revision'])) {
          throw CommandRejected('stale');
        }
        // 大事删除按稳定 fact_key 和创建时签名撤回，编辑后仍有效；位置覆盖保留 revision 守卫。
        affected.cards.add(cardId);
      }
      final args = _args(command);
      // 命令记下了涉及的人工行（args.rows = {表: [id]}）：行已被清理（如 gone 条目清理）→ 撤销不了
      if (args['rows'] case final Map rows) {
        for (final MapEntry(key: table, value: ids) in rows.entries) {
          checkCommandTable(table as String);
          final want = (ids as List).cast<String>().toSet();
          if (want.isEmpty) continue;
          final found = await s.q('SELECT COUNT(*) AS n FROM $table WHERE id IN (${List.filled(want.length, '?').join(',')})', want.toList());
          if (found.single['n'] != want.length) throw CommandRejected('stale');
        }
      }
      if(const {'acceptFieldSuggestion','dismissFieldSuggestion','acceptGroupSuggestion','dismissGroupSuggestion'}.contains(command['kind'])) {
        final table=args['suggestionTable'] as String;
        if(!const {'person_field_suggestions','group_suggestions'}.contains(table))throw CommandRejected('stale');
        if((await s.q('SELECT 1 FROM $table WHERE id=? AND revoked_by_command_id=? AND revoked_utc_ms IS NULL',[args['suggestionId'],command['id']])).isEmpty)throw CommandRejected('stale');
      }
      if (command['kind'] == 'editPerson' && (await s.q('SELECT 1 FROM people WHERE id=?', [args['personId']])).isEmpty) {
        throw CommandRejected('stale');
      }
      if (command['kind'] == 'confirmPerson' && args['newPersonId'] is String) newPeople.add((id: args['newPersonId'] as String, origin: command['id'] as String));
      for (final table in commandOwnedTables) {
        for (final row in await s.q('SELECT * FROM $table WHERE origin_command_id=? OR revoked_by_command_id=?', [command['id'], command['id']])) {
          if (_retiredRow(table, row)) continue;
          // C16 的资料/别名编辑及其撤销均不重建卡片。
          if (command['kind'] != 'editPerson') affected.collect(table, row);
        }
      }
    }
    final undoId = await CommandJournal(s).record('undo', cardId: root['card_id'] as String?, expectedRevision: root['expected_revision'] as int?, args: {
      'commandId': commandId, 'includeLater': includeLater, 'commandIds': [for (final command in plan) command['id']],
    });
    for (final command in plan) {
      final id = command['id'] as String, args = _args(command);
      for (final table in commandOwnedTables) {
        final revoke = table == 'user_relations' ? "state='revoked', revoked_by_command_id=?" : 'revoked_utc_ms=?, revoked_by_command_id=?';
        // 包括同一命令内新建后又作废的行；先改为由 undo 作废，第二步就不会错误地重新启用它们。
        await s.x('UPDATE $table SET $revoke WHERE origin_command_id=?${_liveRows(table)}', [if (table != 'user_relations') s.now, undoId, id]);
        final restore = table == 'user_relations' ? "state='active', revoked_by_command_id=NULL" : 'revoked_utc_ms=NULL, revoked_by_command_id=NULL';
        await s.x('UPDATE $table SET $restore WHERE revoked_by_command_id=?${_liveRows(table)}', [id]);
      }
      if (command['kind'] == 'confirmPerson') {
        for (final pending in (args['handledPendingIds'] as List? ?? const [])) {
          await s.x("UPDATE pending_confirmations SET state='open', resolved_utc_ms=NULL WHERE id=?", [pending]);
        }
      }
      if (command['kind'] == 'editPerson') {
        final old = (args['oldFields'] as Map).cast<String, Object?>();
        final fields = {for (final field in const ['display_name', 'palette_id', 'color_light_argb', 'color_dark_argb', 'met_on'])
          if (old.containsKey(field)) field: old[field]};
        if (fields.isNotEmpty) {
          await s.x('UPDATE people SET ${fields.keys.map((f) => '$f=?').join(', ')} WHERE id=?', [...fields.values, args['personId']]);
        }
      }
      if (args['segmentationUndo'] case final Map snapshot) {
        final cardId = command['card_id'] as String;
        final identities = (snapshot['identities'] as List).cast<Map>();
        await s.x("UPDATE event_identities SET state='retired' WHERE card_id=?", [cardId]);
        for (final row in identities) {
          const fields = ['anchor_revision','anchor_start','anchor_end','anchor_text','anchor_before','anchor_after','state'];
          await s.x('UPDATE event_identities SET ${fields.map((f) => '$f=?').join(',')} WHERE event_key=?',
            [...fields.map((f) => row[f]), row['event_key']]);
        }
        for (final row in (snapshot['overrideStates'] as List).cast<Map>()) {
          await s.x('UPDATE user_overrides SET remap_state=? WHERE id=? AND revoked_utc_ms IS NULL', [row['remap_state'], row['id']]);
        }
        // 人物纠正在 card_person_overrides（v7 之前的快照记在 overrideStates 里，id 不变）
        await restorePersonOverrideStates(s, [...(snapshot['overrideStates'] as List).cast<Map>(), ...(snapshot['personOverrideStates'] as List? ?? const []).cast<Map>()]);
        // 新轮次可能已换了模型切分；没有旧人工覆盖时，只在必要时用逆覆盖精确恢复操作前的段。
        if ((await s.q("SELECT 1 FROM user_overrides WHERE card_id=? AND target_kind='segmentation' AND revoked_utc_ms IS NULL AND remap_state IN ('ok','remapped')", [cardId])).isEmpty) {
          final card = (await s.q('SELECT * FROM cards WHERE id=?', [cardId])).single;
          final extract = jsonDecode((await s.q("SELECT payload_json FROM run_outputs WHERE run_id=? AND stage='extract'", [card['current_run_id']])).single['payload_json'] as String) as Map;
          final model = locateSegments(card['content'] as String, [for (final seg in extract['segments'] as List) (seg as Map)['text'] as String]);
          final before = identities.where((r) => r['state'] == 'active').toList()..sort((a,b) => (a['anchor_start'] as int).compareTo(b['anchor_start'] as int));
          if (model == null || model.length != before.length || List.generate(before.length, (i) =>
              i >= model.length || model[i] != (before[i]['anchor_start'],before[i]['anchor_end'])).any((different) => different)) {
            await CommandJournal(s).insertOwned('user_overrides', undoId, {'id': s.newId(), 'card_id': cardId, 'base_revision': card['revision'],
              'target_kind': 'segmentation', 'operation': 'set', 'created_utc_ms': s.now,
              'value_json': jsonEncode({'boundaries': [for (final row in before) {
                'event_key': row['event_key'], for (final field in const ['anchor_start','anchor_end','anchor_text','anchor_before','anchor_after']) field: row[field],
              }]}),
            });
          }
        }
      }
      if(const {'acceptFieldSuggestion','dismissFieldSuggestion','acceptGroupSuggestion','dismissGroupSuggestion'}.contains(command['kind'])) {
        final table=args['suggestionTable'] as String;
        await s.x("UPDATE $table SET state='open',decided_utc_ms=NULL,revoked_by_command_id=NULL WHERE id=?",[args['suggestionId']]);
      }
      for (final calibration in args['calibrationIds'] as List? ?? const []) {
        // 事件线判断的校准样例已退役：不再撤回
        if ((await s.q("SELECT 1 FROM calibration_examples WHERE id=? AND task IN ('thread_link','thread_kind')", [calibration])).isNotEmpty) continue;
        await deleteCalibrationExample(s, calibration as String);
      }
      await CommandJournal(s).markUndone(id, undoId);
    }
    await rebuild(s, affected);
    for (final person in newPeople) {
      await _cleanPerson(person.id, person.origin);
    }
    return undoId;
  });

  Map<String, Object?> _args(Row command) => (jsonDecode(command['args_json'] as String) as Map).cast<String, Object?>();

  /// 只连实际改动人工行的命令，不把“后来引用同一人物”当成修改原行。
  /// rowid 是持久化的写入先后，避免同毫秒的顺序 ID 按字符串排序后逆序。
  Future<Map<String, Set<String>>> _dependencies(Map<String, Row> active) async {
    final edges = <String, Set<String>>{};
    void edge(Object? from, Object? to) {
      if (from is! String || to is! String || from == to || !active.containsKey(from) || !active.containsKey(to)) return;
      if ((active[to]!['command_order'] as int) > (active[from]!['command_order'] as int)) (edges[from] ??= {}).add(to);
    }
    for (final origin in active.values) {
      if (!const {'splitEvent','mergeWithNext','resetSegmentation','applyCardEdit'}.contains(origin['kind'])) continue;
      final args = _args(origin);
      if (args['segmentationUndo'] is! Map) continue;
      // 段的后续纠正必须先撤销，避免撤销拆分把新摘要/人物改动悄悄挂到别的事件。
      for (final later in active.values) {
        if (later['kind'] != 'undo' && !retiredThreadCommands.contains(later['kind']) && later['card_id'] == origin['card_id']) {
          edge(origin['id'], later['id']);
        }
      }
    }
    for (final table in commandOwnedTables) {
      final rows = [for (final r in await s.q('SELECT * FROM $table')) if (!_retiredRow(table, r)) r];
      final groups = <String, List<Row>>{};
      for (final row in rows) {
        edge(row['origin_command_id'], row['revoked_by_command_id']);
        if (table == personOverrideTable && (row['target_signature'] as String? ?? '').startsWith('add:')) {
          final added = rows.where((r) => r['target_kind'] == 'mention_add' && r['card_id'] == row['card_id'] &&
              r['id'] == (row['target_signature'] as String).substring(4));
          for (final creator in added) { edge(creator['origin_command_id'], row['origin_command_id']); }
        }
        if (table == 'person_group_members') {
          for (final group in await s.q('SELECT origin_command_id FROM person_groups WHERE id=?',[row['group_id']])) {
            edge(group['origin_command_id'],row['origin_command_id']);
          }
        }
        // 其它两张表只有永久主键，不会产生“还原旧行与新建行同唯一键”的冲突。
        final key = switch (table) {
          'person_aliases' => jsonEncode([row['person_id'], row['alias_norm'], row['scope'], row['context_person_id'] ?? '']),
          'rejection_rules' => jsonEncode([row['kind'], row['rule_key']]),
          'person_groups' => row['name'] as String,
          'person_group_members' => jsonEncode([row['group_id'], row['person_id']]),
          _ => null,
        };
        if (key != null) (groups[key] ??= []).add(row);
      }
      for (final group in groups.values) {
        for (final old in group) {
          // 同一命令内新建又作废的行，在撤销时仍保持作废，不会被还原，不构成唯一键冲突。
          if (old['origin_command_id'] == old['revoked_by_command_id']) continue;
          for (final newer in group) {
            // 即使 newer 又被后续命令作废，也必须纳入链，否则撤销其作废者时会再次还原它。
            edge(old['revoked_by_command_id'], newer['origin_command_id']);
          }
        }
      }
    }
    return edges;
  }

  Future<void> _cleanPerson(String personId, String origin) async {
    final person = await s.q('SELECT * FROM people WHERE id=?', [personId]);
    if (person.isEmpty) return;
    if (person.single['is_self'] == 1 || person.single['merged_into'] != null) return;
    var historicalReference = false;
    // JSON 引用与外键同样分类，已作废的 binding 也仍是历史引用。
    final jsonReferences = [
      for (final table in const ['user_overrides', personOverrideTable])
        ...await s.q(
            'SELECT o.origin_command_id, o.revoked_utc_ms FROM $table o WHERE EXISTS ('
            "SELECT 1 FROM json_tree(CASE WHEN json_valid(o.value_json) THEN o.value_json END) j "
            "WHERE j.type='text' AND j.value=?)", [personId]),
    ];
    for (final row in jsonReferences) {
      if (row['revoked_utc_ms'] == null || row['origin_command_id'] != origin) return;
      historicalReference = true;
    }
    for (final table in await s.q("SELECT name FROM sqlite_master WHERE type='table' AND name NOT LIKE 'sqlite_%'")) {
      final name = table['name'] as String;
      for (final fk in await s.q('PRAGMA foreign_key_list("$name")')) {
        if (fk['table'] != 'people') continue;
        final column = fk['from'] as String;
        for (final row in await s.q('SELECT * FROM "$name" WHERE "$column"=?', [personId])) {
          final inactive = switch (name) {
            'person_aliases' => row['revoked_utc_ms'] != null,
            'person_fields' || 'person_group_members' => row['revoked_utc_ms'] != null,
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
      await s.x('DELETE FROM people WHERE id=?', [personId]);
    } else {
      // 07 §3：仅被本命令的已作废行引用，保留历史并归档。
      await s.x('UPDATE people SET archived_utc_ms=? WHERE id=?', [s.now, personId]);
    }
  }
}
