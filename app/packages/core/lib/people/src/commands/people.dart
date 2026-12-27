// 新人物确认（06 §6.1）：确认结果、人工状态、本卡与相关卡片投影同事务提交。
import 'dart:convert';

import 'package:characters/characters.dart';

import '../domain/generic_terms.dart';
import '../domain/identity.dart';
import '../domain/sounds_like.dart';
import '../../../base/src/text/spans.dart';
import '../../../base/src/text/text_mapping.dart';
import '../../../infra/src/db/store.dart';
import '../knowledge/archive.dart' show ensureSelfPerson, pairKeyOf;
import '../network/person_network.dart' show canonicalPeople;
import '../network/story_input.dart' show maxPairLabel;
import '../pipeline/person_resolver.dart';
import '../pipeline/person_resolution_context.dart' show validPersonResolutionSuggestion;
import 'person_calibration.dart';
import '../../../infra/src/commands/command_log.dart';
import '../projection/card_people_rebuild.dart';
import '../projection/card_people_source.dart';
import '../proof/card_fixes.dart' show dropAskedFixes;
import '../proof/proof_commands.dart' show fixWritten;
import '../proof/respell.dart' show ProofText;
import 'people_cards.dart';
import 'person_overrides.dart';
import 'person_profiles.dart';

export '../pipeline/person_resolver.dart' show readPersonResolutionHints, enqueuePeopleResolutions;

export 'person_profiles.dart' show readPersonFields, readGroups, readGroupMembership, readFieldSuggestions, readGroupSuggestions, readPersonView, readPersonThoughts, PersonThought, genderLabel, relationLabel, singleValueLabels;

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
  PeopleCommands(this.s, {required this.proofText});
  @override
  final Store s;

  /// 确认时顺手把听错的名字改进正文用（装配注入卡片命令）。
  final ProofText proofText;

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
    // C16 只编辑人工资料；改名不改匹配别名，也不重建卡片投影。例外：旧名字是听错写成的（听着像新名字），写着它的卡片正文一起改过来
    final oldName = person['display_name'] as String, newName = fields['display_name'] as String?;
    if (newName != null && misheardOf(oldName, newName)) {
      final norm = normalizePersonText(oldName), changed = <Map<String, Object?>>[];
      final mine = {for (final r in await s.q('SELECT DISTINCT card_id FROM card_people WHERE person_id=?', [id])) r['card_id'] as String};
      for (final card in mine.intersection(await personSourceCards(s, {norm}))) {
        changed.addAll(await fixWritten(s, proofText, card, heardNorm: norm, written: newName, personId: id));
      }
      if (changed.isNotEmpty) await log.updateArgs(commandId, {'personId': id, 'oldFields': {for (final field in fields.keys) field: person[field]}, 'fixes': changed});
    }
    return commandId;
  });

  Future<void> _relationToMe(String personId, ({String kind, bool personIsA, String? label})? relation, String commandId) async {
    final selves = await s.q('SELECT id FROM people WHERE is_self=1');
    if (selves.isEmpty && relation == null) return; // 清空本来就不存在的关系，无须建立“我”。
    final self = await ensureSelfPerson(s);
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

  /// 你自己说两个人（都不是"我"）是什么关系（docs/autobiography-plan.md §7.2 N6）：以后以它为准，来龙去脉照样更新；
  /// [label] 空 = 去掉你标的。一对人只留一条。可撤销，返回命令 ID。
  Future<String> setPairLabel(String x, String y, String label) => s.tx(() async {
    final text = label.trim();
    if (text.characters.length > maxPairLabel) throw CommandRejected('too_long');
    final canon = await canonicalPeople(s), pair = pairKeyOf(canon[x] ?? x, canon[y] ?? y);
    final [a, b] = pair.split('|');
    final live = await s.q('SELECT id FROM people WHERE id IN (?, ?) AND is_self = 0 AND archived_utc_ms IS NULL', [a, b]);
    if (live.length != 2) throw CommandRejected('no_person');
    final log = CommandJournal(s);
    final commandId = await log.record('setPairLabel', args: {'a': a, 'b': b, 'label': text});
    for (final r in await s.q("SELECT relation_key, a_person_id, b_person_id FROM user_relations WHERE state = 'active'")) {
      if (pairKeyOf(canon[r['a_person_id']]!, canon[r['b_person_id']]!) == pair) await log.revoke('user_relations', r['relation_key'] as String, commandId);
    }
    if (text.isNotEmpty) {
      await log.insertOwned('user_relations', commandId, {
        'relation_key': s.newId(), 'a_person_id': a, 'b_person_id': b, 'kind': 'other', 'directed': 0,
        'period': 'current', 'label': text, 'state': 'active', 'created_utc_ms': s.now,
      });
    }
    return commandId;
  });

  /// 06 §6.1 确认事务。返回人物 id（NotAPerson → null）与供撤销使用的命令 ID。
  /// [fields]：新建人物时一起填上的默认资料（确认面板里点选的 AI 判断，docs/person-views-plan.md §2）；同一个命令，撤销时一起撤。
  /// [written]：这个写法是听错的，该写成它（docs/autobiography-plan.md §7.1 A5）：正文改过来，听错的写法不记成别名，只记"听错过"；
  /// 别的卡里同样写法、也还没确认的一起改。
  Future<({String? personId, String commandId})> confirmPerson(String pendingId, PersonChoice choice,
      {required int generation, Map<String, String> fields = const {}, String? written}) async {
    final fixed = written?.trim() ?? '';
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
      final source = await currentCardPeople(s, card), version = source?.version;
      final payload = _payload(pending['payload_json']);
      // 版本、观察、代际任何一样不是当前的：这条过期，重建后（有来源时）会按当前结果重新打开
      if (source == null || version == null || pending['card_revision'] != version.revision || pending['generation'] != version.generation ||
          payload['observation_id'] != version.observationId) {
        await s.x("UPDATE pending_confirmations SET state='expired', resolved_utc_ms=? WHERE id=?", [s.now, pendingId]);
        await rebuildCardPeople(s, cardId);
        return (stale: true, personId: null as String?, commandId: ''); // 此分支必须正常退出事务，提交后才抛 stale
      }

      final alias = payload['alias'], descriptor = payload['descriptor'], key = payload['pending_person_key'];
      if (alias is! String || descriptor is! String || key is! String ||
          payload['card_id'] != cardId || payload['card_revision'] != card['revision'] || payload['generation'] != generation ||
          key != pendingPersonKey(cardId, alias, descriptor) || pending['dedupe_key'] != 'person:$key') {
        throw CommandRejected('stale');
      }
      final aliasNorm = normalizePersonText(alias);
      // 第一处位置：按段序，段内按起点（卡级人物结果的 spans 已按起点排好）
      final positions = [
        for (final r in await s.q('SELECT spans_json FROM card_people WHERE card_id=? AND observation_id=? AND pending_key=? ORDER BY segment',
            [cardId, version.observationId, key]))
          ...(jsonDecode(r['spans_json'] as String) as List).cast<List>(),
      ];
      final span = positions.isEmpty ? locateNth(card['content'] as String, alias, 1) : (positions.first[0] as int, positions.first[1] as int);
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
      var sharedChanged = false, fixing = false;
      if (choice is NotAPerson) {
        sharedChanged = await _rejectAlias(aliasNorm, commandId);
        // 同写法的全部称呼，在每段的第一处位置写删除
        final surfaces = <String>{alias, for (final p in source.content.input.refs) if (normalizePersonText(p.surface) == aliasNorm) p.surface};
        for (final (start, end) in source.content.segments) {
          final at = [for (final surface in surfaces) locateNth((card['content'] as String).substring(start, end), surface, 1)]
              .whereType<(int, int)>().toList()..sort((a, b) => a.$1.compareTo(b.$1));
          if (at.isNotEmpty) {
            await _override(card, key, TextAnchor.at(card['content'] as String, start + at.first.$1, start + at.first.$2), 'mention', 'delete', commandId, source: source);
          }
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
          for (final (i, MapEntry(:key, :value)) in fields.entries.indexed) {
            if (!singleValueLabels.contains(key) || value.trim().isEmpty) continue;
            await log.insertOwned('person_fields', commandId,
                {'id': s.newId(), 'person_id': personId, 'label': key, 'value': value.trim(), 'position': i, 'created_utc_ms': s.now});
          }
        } else {
          personId = await _finalPerson((choice as ExistingPerson).personId);
        }
        await _override(card, key, anchor, 'person_binding', 'set', commandId, personId: personId);
        // 参数规则：显式 context 优先；没有 context 时，仅 remember 且非泛称才写 global。
        if (fixed.isNotEmpty && normalizePersonText(fixed) != aliasNorm) {
          if (choice is NewPerson) await _rememberAlias(personId, fixed, normalizePersonText(fixed), null, commandId);
          fixing = true;
        } else if (context != null || (remember && !isGenericPersonTerm(alias))) {
          sharedChanged = await _rememberAlias(personId, alias, aliasNorm, context, commandId, source: choice is ExistingPerson ? 'user' : 'confirm'); // "TA 也叫这个"
        }
      }
      if(resolutionHint!=null)await recordPersonCalibration(s,commandId:commandId,cardId:cardId,pendingKey:key,hint:resolutionHint,personId:personId,notAPerson:choice is NotAPerson);
      await s.x('UPDATE pending_confirmations SET state=?, resolved_utc_ms=? WHERE id=?', [choice is NotAPerson ? 'rejected' : 'accepted', s.now, pendingId]);
      if (fixing) {
        final changed = [
          for (final c in {cardId, ...await personPendingCards(s, aliasNorm)}) ...await fixWritten(s, proofText, c, heardNorm: aliasNorm, written: fixed, personId: personId!),
        ];
        final args = _payload((await s.q('SELECT args_json FROM command_log WHERE id=?', [commandId])).single['args_json']);
        await log.updateArgs(commandId, {...args.cast<String, Object?>(), 'fixes': changed});
      } else {
        await dropAskedFixes(s, alias); // 问过"是不是 TA"的写法有答案了，正文里不再标
      }
      await rebuildCardPeople(s, cardId);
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

  /// [source]：提及覆盖要的段与证据键（覆盖所在的第一段）；人物绑定不需要。
  Future<void> _override(Row card, String key, TextAnchor anchor, String kind, String operation, String commandId, {String? personId, CardPeopleSource? source}) async {
    String? eventKey;
    if (kind == 'mention' && source != null) {
      final i = source.content.segments.indexWhere((seg) => seg.$1 <= anchor.start && seg.$2 >= anchor.end);
      if (i >= 0) eventKey = source.content.evidenceKeys[i];
    }
    await insertPersonOverride(s, commandId, cardId: card['id'] as String, baseRevision: card['revision'] as int, kind: kind, eventKey: eventKey,
        signature: kind == 'mention' ? 'alias:${normalizePersonText(anchor.text)}' : 'pending:$key', anchor: anchor, operation: operation,
        value: operation == 'set' ? {'person_id': personId} : null);
  }

  Future<bool> _rememberAlias(String personId, String alias, String norm, String? context, String commandId, {String source = 'confirm'}) async {
    final scope = context == null ? 'global' : 'with_context';
    final old = await s.q('SELECT 1 FROM person_aliases WHERE person_id=? AND alias_norm=? AND scope=? AND context_person_id IS ? AND revoked_utc_ms IS NULL',
        [personId, norm, scope, context]);
    if (old.isNotEmpty) return false;
    // 06 §3.1：只新建；已作废历史行不复用，也不在普通命令中还原。
    await CommandJournal(s).insertOwned('person_aliases', commandId, {
      'id': s.newId(), 'person_id': personId, 'alias': alias, 'alias_norm': norm, 'scope': scope,
      'context_person_id': context, 'source': source, 'created_utc_ms': s.now,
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
      if (card != currentCard) await rebuildCardPeople(s, card);
    }
  }
}
