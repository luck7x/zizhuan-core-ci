// 撤销（06 §3.1）：逆向人工层改动、重开被处理的待确认，再统一重建受影响的卡；任何失败整笔回滚。
// 退役的命令拒绝撤销（retired，零写入）：事件线（milestones-plan §7.3）与逐卡识别的事件命令（extraction-retire-plan §7）。
// 退役的行（事件的覆盖、事件线 / 大事 / AI 关系的拒绝规则）不恢复、不作废，也不进依赖图。
import 'dart:convert';

import '../../cards/src/cards.dart' show untouchedSince;
import '../../infra/src/calibration/calibration.dart';
import '../../infra/src/commands/command_log.dart';
import '../../infra/src/db/confirmations.dart';
import '../../infra/src/db/store.dart';
import '../../people/src/commands/person_merge.dart' show mergeCommandKind, unmergePeople;
import '../../people/src/commands/person_overrides.dart';
import '../../people/src/commands/person_undo.dart';
import '../../people/src/projection/card_people_rebuild.dart';
import '../../people/src/proof/proof_commands.dart' show proofCommandKind, undoFixes;
import '../../people/src/proof/respell.dart' show ProofText;

/// 退役的命令（日志里保留历史，不再执行撤销）。
const retiredCommands = {
  // 事件线
  'createThread', 'editThread', 'archiveThread', 'linkThread', 'unlinkThread', 'linkThreadMany', 'setThreadStatus', 'markKey',
  'answerCheckin', 'confirmPossible', 'rejectPossible', 'answerStatusChange', 'acceptSuggestion', 'rejectSuggestion',
  'acceptInstantHint', 'dismissInstantHint',
  // 逐卡识别的事件：拆合、时间、时态、概括，TA 的大事，AI 关系；AI 修改框（当年可能同时改了事件和人物，整条不再撤销）
  'splitEvent', 'mergeWithNext', 'resetSegmentation', 'overrideEventTime', 'overrideTense', 'overrideSummary', 'resetEvent',
  'deleteMilestone', 'rejectRelation', 'applyCardEdit',
};


/// 退役的拒绝规则（事件线、大事、AI 关系）。
const _retiredRules = {'new_thread', 'thread_link', 'milestone', 'relation'};

bool _retiredRow(String table, Row row) => table == 'rejection_rules' && _retiredRules.contains(row['kind']);

/// 同一条件写成 SQL（恢复 / 作废那一步用）。
String _liveRows(String table) =>
    table == 'rejection_rules' ? " AND kind NOT IN (${_retiredRules.map((k) => "'$k'").join(',')})" : '';

class UndoCommands {
  UndoCommands(this.s, {required this.proofText});
  final Store s;

  /// 撤销校对时把字换回来用（装配注入卡片命令）。
  final ProofText proofText;

  /// 还会撤销的人工表（事件的覆盖 user_overrides 已退役，v18 删表）。只看库里有的：升级测试会在旧版本的库上撤销（那时还没有后来加的表）。
  List<String> _tables = commandOwnedTables;

  Future<String> undo(String commandId, {bool includeLater = false}) => s.tx(() async {
    final existing = {for (final r in await s.q("SELECT name FROM sqlite_master WHERE type='table'")) r['name'] as String};
    _tables = [for (final t in commandOwnedTables) if (existing.contains(t)) t];
    final all = await s.q('SELECT rowid AS command_order, * FROM command_log ORDER BY rowid');
    final active = {for (final row in all) if (row['undone_utc_ms'] == null) row['id'] as String: row};
    final root = active[commandId];
    if (root == null) throw CommandRejected('stale');
    // 待定：undo 本身的撤销（redo）没有协议；本轮拒绝，避免只还原人工行却不还原命令状态。
    if (root['kind'] == 'undo') throw CommandRejected('stale');
    if (retiredCommands.contains(root['kind'])) throw CommandRejected('retired');
    final edges = await _dependencies(active);
    final ids = <String>{commandId}, todo = <String>[commandId];
    while (todo.isNotEmpty) {
      for (final child in edges[todo.removeLast()] ?? const <String>{}) {
        if (ids.add(child)) todo.add(child);
      }
    }
    if (ids.length > 1 && !includeLater) throw CommandRejected('later_changes');
    final plan = [for (final id in ids) active[id]!]..sort((a, b) => (b['command_order'] as int).compareTo(a['command_order'] as int));
    final affected = AffectedPeopleCards(), newPeople = <({String id, String origin})>[];
    for (final command in plan) {
      if (command['kind'] == 'undo') throw CommandRejected('stale');
      if (retiredCommands.contains(command['kind'])) throw CommandRejected('retired');
      final cardId = command['card_id'] as String?;
      if (cardId != null) {
        final cards = await s.q('SELECT * FROM cards WHERE id=?', [cardId]);
        if (cards.isEmpty || cards.single['deleted_utc_ms'] != null ||
            (command['expected_revision'] != null && !untouchedSince(cards.single, command['expected_revision'] as int))) {
          throw CommandRejected('stale');
        }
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
      for (final table in _tables) {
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
      for (final table in _tables) {
        final revoke = table == 'user_relations' ? "state='revoked', revoked_by_command_id=?" : 'revoked_utc_ms=?, revoked_by_command_id=?';
        // 包括同一命令内新建后又作废的行；先改为由 undo 作废，第二步就不会错误地重新启用它们。
        await s.x('UPDATE $table SET $revoke WHERE origin_command_id=?${_liveRows(table)}', [if (table != 'user_relations') s.now, undoId, id]);
        final restore = table == 'user_relations' ? "state='active', revoked_by_command_id=NULL" : 'revoked_utc_ms=NULL, revoked_by_command_id=NULL';
        await s.x('UPDATE $table SET $restore WHERE revoked_by_command_id=?${_liveRows(table)}', [id]);
      }
      if (command['kind'] == 'confirmPerson') {
        await reopenConfirmations(s, (args['handledPendingIds'] as List? ?? const []).cast<String>());
      }
      if (command['kind'] == 'editPerson') await restorePersonFields(s, args);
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
    for (final command in plan) {
      if (command['kind'] == mergeCommandKind) affected.cards.addAll(await unmergePeople(s, command['id'] as String, _args(command)));
    }
    // 校对改过的字换回来（people/src/proof）：单独一条校对命令、一处都换不回去（之后又改过）时，整个撤销不算
    for (final command in plan) {
      final fixes = _args(command)['fixes'];
      if (fixes is List && fixes.isNotEmpty && !await undoFixes(s, proofText, fixes.cast<Map>()) && command['kind'] == proofCommandKind) throw CommandRejected('stale');
    }
    // 顺序不能换：先重建，再清理新建的人物。清理要看重建后还有没有引用这个人，先清理就收不掉
    await affected.rebuild(s);
    for (final person in newPeople) {
      await cleanUndonePerson(s, person.id, person.origin);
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
    for (final table in _tables) {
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
}
