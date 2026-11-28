// 新人物确认（06 §6.1）：确认结果、人工状态、本卡与相关卡片投影同事务提交。
import 'dart:convert';

import '../domain/generic_terms.dart';
import '../domain/identity.dart';
import '../../../base/src/text/spans.dart';
import '../../../base/src/text/text_mapping.dart';
import '../../../infra/src/db/store.dart';
import '../pipeline/person_resolver.dart';
import '../pipeline/person_resolution_context.dart' show validPersonResolutionSuggestion;
import 'person_calibration.dart';
import '../../../legacy/extraction/src/projection/rebuild.dart';
import '../../../infra/src/commands/command_log.dart';
import 'people_cards.dart';
import 'person_profiles.dart';

export '../pipeline/person_resolver.dart' show readPersonResolutionHints, enqueuePeopleResolutions;

export 'person_profiles.dart' show readPersonFields, readGroups, readGroupMembership, readFieldSuggestions, readGroupSuggestions;

sealed class PersonChoice { const PersonChoice(); }

final class NewPerson extends PersonChoice {
  const NewPerson({this.name, this.remember = true, this.contextPersonId});
  final String? name;
  final bool remember;
  final String? contextPersonId;
}

final class ExistingPerson extends PersonChoice {
  const ExistingPerson(this.personId, {this.remember = true, this.contextPersonId});
  final String personId;
  final bool remember;
  final String? contextPersonId;
}

final class NotAPerson extends PersonChoice { const NotAPerson(); }

class PeopleCommands with PersonProfileCommands, PersonSuggestionCommands {
  PeopleCommands(this.s);
  @override
  final Store s;

  /// C16：编辑人物资料；只记录本次改动字段的旧值，别名沿用命令行的新建/作废机制。
  Future<String> editPerson(String id, {String? name, int? palette, List<String> addAliases = const [],
      List<String> removeAliasIds = const [], String? metOn, bool clearMetOn = false,
      ({String kind, bool personIsA, String? label})? relationToMe, bool clearRelationToMe = false}) => s.tx(() async {
    if (relationToMe != null && clearRelationToMe) throw CommandRejected('conflict');
    if (relationToMe != null && !const {'family', 'partner', 'friend', 'classmate', 'colleague', 'acquaintance',
        'teacher_student', 'superior_subordinate'}.contains(relationToMe.kind)) {
      throw CommandRejected('bad_kind');
    }
    final rows = await s.q('SELECT * FROM people WHERE id=? AND merged_into IS NULL AND archived_utc_ms IS NULL', [id]);
    if (rows.isEmpty) throw CommandRejected('no_person');
    final person = rows.single, fields = <String, Object?>{};
    if ((relationToMe != null || clearRelationToMe) && person['is_self'] == 1) throw CommandRejected('no_person');
    if (name != null) {
      if (name.trim().isEmpty) throw CommandRejected('empty');
      fields['display_name'] = name.trim();
    }
    if (palette != null) {
      if (palette < 0 || palette > 11) throw CommandRejected('invalid_value');
      fields.addAll({'palette_id': palette, 'color_light_argb': null, 'color_dark_argb': null});
    }
    if (clearMetOn) {
      fields['met_on'] = null;
    } else if (metOn != null) {
      final date = DateTime.tryParse('${metOn}T00:00:00Z');
      if (!RegExp(r'^\d{4}-\d{2}-\d{2}$').hasMatch(metOn) || date == null || date.year < 1 ||
          date.toIso8601String().substring(0, 10) != metOn) {
        throw CommandRejected('invalid_value');
      }
      fields['met_on'] = metOn;
    }
    final aliases = await s.q('SELECT * FROM person_aliases WHERE person_id=? AND revoked_utc_ms IS NULL', [id]);
    final remove = removeAliasIds.toSet();
    if (!remove.every((aliasId) => aliases.any((a) => a['id'] == aliasId))) throw CommandRejected('stale');
    final log = CommandJournal(s);
    final commandId = await log.record('editPerson', args: {
      'personId': id, 'oldFields': {for (final field in fields.keys) field: person[field]},
    });
    if (fields.isNotEmpty) {
      await s.x('UPDATE people SET ${fields.keys.map((f) => '$f=?').join(', ')} WHERE id=?', [...fields.values, id]);
    }
    for (final aliasId in remove) { await log.revoke('person_aliases', aliasId, commandId); }
    final norms = {for (final alias in aliases) if (!remove.contains(alias['id'])) alias['alias_norm'] as String};
    final nameNorm = normalizePersonText((fields['display_name'] ?? person['display_name']) as String);
    for (final alias in addAliases) {
      final norm = normalizePersonText(alias);
      if (norm.isEmpty || norm == nameNorm || !norms.add(norm)) continue;
      await log.insertOwned('person_aliases', commandId, {
        'id': s.newId(), 'person_id': id, 'alias': alias, 'alias_norm': norm, 'scope': 'global',
        'source': 'user', 'created_utc_ms': s.now,
      });
    }
    if (relationToMe != null || clearRelationToMe) await _relationToMe(id, relationToMe, commandId);
    await enqueuePeopleResolutions(s);
    // C16 只编辑人工资料；改名不改匹配别名，也不重建卡片投影。
    return commandId;
  });

  Future<void> _relationToMe(String personId, ({String kind, bool personIsA, String? label})? relation, String commandId) async {
    final selves = await s.q('SELECT id FROM people WHERE is_self=1');
    if (selves.isEmpty && relation == null) return; // 清空本来就不存在的关系，无须建立“我”。
    final self = selves.isEmpty ? s.newId() : selves.single['id'] as String;
    if (selves.isEmpty) {
      await s.x("INSERT INTO people (id, display_name, palette_id, is_self, confirmed_utc_ms) VALUES (?, '我', 0, 1, ?)", [self, s.now]);
    }
    final active = await s.q("SELECT * FROM user_relations WHERE state='active' AND "
        '((a_person_id=? AND b_person_id=?) OR (a_person_id=? AND b_person_id=?))', [self, personId, personId, self]);
    final fields = <String, Object?>{};
    if (relation != null) {
      final directed = const {'teacher_student', 'superior_subordinate'}.contains(relation.kind);
      var a = directed && relation.personIsA ? personId : self, b = directed && relation.personIsA ? self : personId;
      // 冻结表要求无向关系 a < b；有向关系严格按 personIsA 决定老师/上级的一端。
      if (!directed && a.compareTo(b) > 0) { final swap = a; a = b; b = swap; }
      final label = relation.label?.trim();
      fields.addAll({'a_person_id': a, 'b_person_id': b, 'kind': relation.kind, 'directed': directed ? 1 : 0,
        'period': 'current', 'label': label == null || label.isEmpty ? null : label});
      if (active.length == 1 && fields.entries.every((f) => active.single[f.key] == f.value)) return;
    }
    final journal = CommandJournal(s);
    for (final row in active) { await journal.revoke('user_relations', row['relation_key'] as String, commandId); }
    if (relation != null) {
      await journal.insertOwned('user_relations', commandId, {...fields, 'relation_key': s.newId(), 'state': 'active', 'created_utc_ms': s.now});
    }
  }

  /// 06 §6.1 确认事务。返回人物 id（NotAPerson → null）与供撤销使用的命令 ID。
  Future<({String? personId, String commandId})> confirmPerson(String pendingId, PersonChoice choice, {required int generation}) async {
    final result = await s.tx(() async {
      final rows = await s.q('SELECT * FROM pending_confirmations WHERE id=?', [pendingId]);
      if (rows.isEmpty) throw CommandRejected('stale');
      final pending = rows.single;
      if (pending['state'] != 'open' || pending['generation'] != generation ||
          !const {'new_person', 'person_choice'}.contains(pending['kind'])) {
        throw CommandRejected('stale');
      }
      final cards = await s.q('SELECT * FROM cards WHERE id=?', [pending['card_id']]);
      if (cards.isEmpty || cards.single['deleted_utc_ms'] != null) throw CommandRejected('stale');
      final card = cards.single, cardId = card['id'] as String;
      if (pending['card_revision'] != card['revision'] || pending['generation'] != card['analysis_generation']) {
        await s.x("UPDATE pending_confirmations SET state='expired', resolved_utc_ms=? WHERE id=?", [s.now, pendingId]);
        await rebuildProjection(s, cardId);
        return (stale: true, personId: null as String?, commandId: ''); // 此分支必须正常退出事务，提交后才抛 stale
      }

      final payload = _payload(pending['payload_json']);
      final alias = payload['alias'], descriptor = payload['descriptor'], key = payload['pending_person_key'];
      if (alias is! String || descriptor is! String || key is! String ||
          payload['card_id'] != cardId || payload['card_revision'] != card['revision'] || payload['generation'] != generation ||
          key != pendingPersonKey(cardId, alias, descriptor) || pending['dedupe_key'] != 'person:$key') {
        throw CommandRejected('stale');
      }
      final aliasNorm = normalizePersonText(alias);
      final positions = await s.q(
          'SELECT a.span_start, a.span_end FROM mention_spans a JOIN mentions m ON m.id=a.mention_id JOIN events e ON e.event_key=m.event_key '
          'WHERE e.card_id=? AND e.source_revision=? AND m.pending_person_key=? ORDER BY e.ordinal, a.span_start LIMIT 1', [cardId, card['revision'], key]);
      final span = positions.isEmpty ? locateNth(card['content'] as String, alias, 1) : (positions.single['span_start'] as int, positions.single['span_end'] as int);
      if (aliasNorm.isEmpty || span == null) throw CommandRejected('stale');
      final anchor = TextAnchor.at(card['content'] as String, span.$1, span.$2);
      final contextId = switch (choice) {
        NewPerson(:final contextPersonId) || ExistingPerson(:final contextPersonId) => contextPersonId,
        NotAPerson() => null,
      };
      final context = contextId == null ? null : await _finalPerson(contextId);
      final choiceArgs = switch (choice) {
        NewPerson(:final name, :final remember, :final contextPersonId) => {'kind': 'newPerson', 'name': name, 'remember': remember, 'contextPersonId': contextPersonId},
        ExistingPerson(:final personId, :final remember, :final contextPersonId) => {'kind': 'existingPerson', 'personId': personId, 'remember': remember, 'contextPersonId': contextPersonId},
        NotAPerson() => {'kind': 'notAPerson'},
      };
      final resolutionHint = await validPersonResolutionSuggestion(s,key);
      final log = CommandJournal(s);
      final commandId = await log.record('confirmPerson', cardId: cardId, expectedRevision: card['revision'] as int, args: {
        'pendingId': pendingId, 'handledPendingIds': [pendingId], 'choice': choiceArgs, 'generation': generation,
        'aliasNorm': aliasNorm, 'newPersonId': null,
      });
      String? personId;
      var sharedChanged = false;
      if (choice is NotAPerson) {
        sharedChanged = await _rejectAlias(aliasNorm, commandId);
        final surfaces = <String>{alias};
        final outputs = await s.q("SELECT payload_json FROM run_outputs WHERE run_id=? AND stage='extract'", [card['current_run_id']]);
        if (outputs.isNotEmpty) {
          final extract = jsonDecode(outputs.single['payload_json'] as String) as Map;
          for (final observed in (extract['people'] as List).cast<Map>()) {
            final surface = observed['surface'] as String;
            if (normalizePersonText(surface) == aliasNorm) surfaces.add(surface);
          }
        }
        for (final event in await s.q('SELECT span_start, span_end FROM events WHERE card_id=? ORDER BY ordinal', [cardId])) {
          final start = event['span_start'] as int, end = event['span_end'] as int;
          final at = [for (final surface in surfaces) locateNth((card['content'] as String).substring(start, end), surface, 1)]
              .whereType<(int, int)>().toList()..sort((a, b) => a.$1.compareTo(b.$1));
          if (at.isNotEmpty) await _override(card, key, TextAnchor.at(card['content'] as String, start + at.first.$1, start + at.first.$2), 'mention', 'delete', commandId);
        }
      } else {
        final remember = switch (choice) {
          NewPerson(:final remember) || ExistingPerson(:final remember) => remember,
          NotAPerson() => false,
        };
        if (choice is NewPerson) {
          final name = choice.name ?? alias;
          if (name.trim().isEmpty) throw CommandRejected('invalid_name');
          final count = (await s.q('SELECT COUNT(*) AS n FROM people WHERE is_self=0')).single['n'] as int;
          personId = s.newId();
          final args = _payload((await s.q('SELECT args_json FROM command_log WHERE id=?', [commandId])).single['args_json']);
          await log.updateArgs(commandId, {...args.cast<String, Object?>(), 'newPersonId': personId});
          await s.x('INSERT INTO people (id, display_name, palette_id, confirmed_utc_ms) VALUES (?, ?, ?, ?)', [personId, name, count % 12, s.now]);
        } else {
          personId = await _finalPerson((choice as ExistingPerson).personId);
        }
        await _override(card, key, anchor, 'person_binding', 'set', commandId, personId: personId);
        // 参数规则：显式 context 优先；没有 context 时，仅 remember 且非泛称才写 global。
        if (context != null || (remember && !isGenericPersonTerm(alias))) {
          sharedChanged = await _rememberAlias(personId, alias, aliasNorm, context, commandId);
        }
      }
      if(resolutionHint!=null)await recordPersonCalibration(s,commandId:commandId,cardId:cardId,pendingKey:key,hint:resolutionHint,personId:personId,notAPerson:choice is NotAPerson);
      await s.x('UPDATE pending_confirmations SET state=?, resolved_utc_ms=? WHERE id=?', [choice is NotAPerson ? 'rejected' : 'accepted', s.now, pendingId]);
      await rebuildProjection(s, cardId);
      if (sharedChanged) await _rebuildRelated(cardId, aliasNorm);
      return (stale: false, personId: personId, commandId: commandId);
    });
    if (result.stale) throw CommandRejected('stale');
    return (personId: result.personId, commandId: result.commandId);
  }

  Map _payload(Object? json) {
    if (json is! String) throw CommandRejected('stale');
    try {
      final value = jsonDecode(json);
      if (value is Map) return value;
    } on FormatException {
      throw CommandRejected('stale');
    }
    throw CommandRejected('stale');
  }

  Future<String> _finalPerson(String id) async {
    final visited = <String>{};
    while (visited.add(id)) {
      final rows = await s.q('SELECT merged_into FROM people WHERE id=?', [id]);
      if (rows.isEmpty) throw CommandRejected('no_person');
      final next = rows.single['merged_into'] as String?;
      if (next == null) return id;
      id = next;
    }
    // 无法选定有效的最终人物，拒绝确认，避免合并链成环导致无限等待。
    throw CommandRejected('no_person');
  }

  Future<void> _override(Row card, String key, TextAnchor anchor, String kind, String operation, String commandId, {String? personId}) async {
    String? eventKey;
    if (kind == 'mention') {
      final events = await s.q('SELECT event_key FROM events WHERE card_id=? AND source_revision=? AND span_start<=? AND span_end>=? ORDER BY ordinal LIMIT 1',
          [card['id'], card['revision'], anchor.start, anchor.end]);
      if (events.isNotEmpty) eventKey = events.single['event_key'] as String;
    }
    await CommandJournal(s).insertOwned('user_overrides', commandId, {
      'id': s.newId(), 'card_id': card['id'], 'base_revision': card['revision'], 'target_kind': kind, 'event_key': eventKey,
      'target_signature': kind == 'mention' ? 'alias:${normalizePersonText(anchor.text)}' : 'pending:$key', 'anchor_start': anchor.start, 'anchor_end': anchor.end, 'anchor_text': anchor.text,
      'anchor_before': anchor.before, 'anchor_after': anchor.after, 'operation': operation,
      'value_json': operation == 'set' ? jsonEncode({'person_id': personId}) : null, 'created_utc_ms': s.now,
    });
  }

  Future<bool> _rememberAlias(String personId, String alias, String norm, String? context, String commandId) async {
    final scope = context == null ? 'global' : 'with_context';
    final old = await s.q('SELECT 1 FROM person_aliases WHERE person_id=? AND alias_norm=? AND scope=? AND context_person_id IS ? AND revoked_utc_ms IS NULL',
        [personId, norm, scope, context]);
    if (old.isNotEmpty) return false;
    // 06 §3.1：只新建；已作废历史行不复用，也不在普通命令中还原。
    await CommandJournal(s).insertOwned('person_aliases', commandId, {
      'id': s.newId(), 'person_id': personId, 'alias': alias, 'alias_norm': norm, 'scope': scope,
      'context_person_id': context, 'source': 'confirm', 'created_utc_ms': s.now,
    });
    return true;
  }

  Future<bool> _rejectAlias(String norm, String commandId) async {
    final old = await s.q("SELECT 1 FROM rejection_rules WHERE kind='not_a_person' AND rule_key=? AND revoked_utc_ms IS NULL", [norm]);
    if (old.isNotEmpty) return false;
    await CommandJournal(s).insertOwned('rejection_rules', commandId, {'id': s.newId(), 'kind': 'not_a_person', 'rule_key': norm, 'rejected_utc_ms': s.now});
    return true;
  }

  Future<void> _rebuildRelated(String currentCard, String aliasNorm) async {
    for (final card in await personPendingCards(s, aliasNorm)) {
      if (card != currentCard) await rebuildProjection(s, card);
    }
  }
}
