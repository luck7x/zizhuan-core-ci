// 人物纠正命令（docs/people-plan.md S4，原逐卡识别的 CorrectionCommands 里的改提及、补人、恢复、恢复预览）。
// 目标按卡级人物结果核对；段序、证据键与认人输入由宿主给出（CardPeopleHost），人工层写进 card_person_overrides，重建经宿主。
import 'dart:convert';

import '../../../base/src/text/text_mapping.dart';
import '../../../infra/src/commands/command_log.dart';
import '../../../infra/src/db/store.dart';
import '../card_people_host.dart';
import '../projection/mention_overrides.dart';
import '../projection/people.dart';
import '../projection/person_signatures.dart';
import 'person_overrides.dart';

/// 纠正目标：证据键（现在是事件键）+ 定位签名（card_people.selectors 里的一项）。
typedef MentionTarget = ({String eventKey, String selector});

/// 核对过的目标：锚点取这个人在段里的第一处位置（人工补的人没有位置时取整段）。
typedef PersonTarget = ({MentionTarget target, TextAnchor anchor, MentionDraft object});

/// 核对目标：证据键属于当前卡、签名在卡级人物结果里、按当前人工层求值后唯一且仍存在；否则 not_found。
Future<List<PersonTarget>> resolvePersonTargets(Store s, CardPeopleSource source, Row card, List<MentionTarget> targets) async {
  final cardId = card['id'] as String, keys = source.evidenceKeys, segs = source.segments;
  for (final target in targets.toSet()) {
    if (!keys.contains(target.eventKey)) throw CommandRejected('not_found');
  }
  final objects = await rebuildPeople(s, card, source.input, keys, segs, persist: false);
  final selected = <PersonTarget>[];
  for (final target in targets.toSet()) {
    final rows = await s.q('SELECT selectors FROM card_people WHERE card_id=? AND evidence_key=?', [cardId, target.eventKey]);
    if (!rows.any((m) => (jsonDecode(m['selectors'] as String) as List).contains(target.selector))) throw CommandRejected('not_found');
    final ordinal = keys.indexOf(target.eventKey);
    final matches = objects.where((m) => m.segment == ordinal && m.selector == target.selector).toList();
    if (matches.length != 1 || !matches.single.exists) throw CommandRejected('not_found');
    final object = matches.single;
    final start = object.spans.isEmpty ? null : object.spans.keys.reduce((a, b) => a < b ? a : b);
    // 待定（沿用 E2a）：人工补人没有原文位置时，C7 沿用事件范围作为证据锚点，不生成整段人名下划线。
    final anchor = start == null ? TextAnchor.at(card['content'] as String, segs[ordinal].$1, segs[ordinal].$2)
        : TextAnchor.at(card['content'] as String, segs[ordinal].$1 + start, segs[ordinal].$1 + object.spans[start]!);
    selected.add((target: target, anchor: anchor, object: object));
  }
  return selected;
}

/// 同一定位目标上仍有效的提及覆盖（按现有锚点归段；归不了段时按原证据键）。
Future<List<Row>> matchingPersonOverrides(Store s, CardPeopleSource source, String cardId, MentionTarget target) async {
  final keys = source.evidenceKeys, segments = source.segments, ordinal = keys.indexOf(target.eventKey);
  return [for (final row in await s.q("SELECT * FROM card_person_overrides WHERE card_id=? AND target_kind='mention' AND target_signature=? AND revoked_utc_ms IS NULL ORDER BY created_utc_ms,id", [cardId, target.selector]))
    if (mentionOverrideSegment(row, keys, segments) == ordinal || (mentionOverrideSegment(row, keys, segments) == null && row['event_key'] == target.eventKey)) row];
}

/// 写一条人物覆盖（锚点、证据键与签名取自目标）。
Future<void> insertTargetOverride(Store s, String command, String cardId, MentionTarget target, int revision, String kind, TextAnchor anchor, String operation, Map fields) =>
    insertPersonOverride(s, command, cardId: cardId, baseRevision: revision, kind: kind, eventKey: target.eventKey, signature: target.selector,
        anchor: anchor, operation: operation, value: fields);

class PersonCorrectionCommands {
  PersonCorrectionCommands(this.s, {required this.host});
  final Store s;
  final CardPeopleHost host;

  Future<String> overrideMention(String cardId, List<MentionTarget> targets,
      {String? personId, String? role, bool delete = false, required int expectedRevision, required String expectedRunId}) => s.tx(() async {
    if (targets.isEmpty) throw CommandRejected('not_found');
    if ((role != null && !const {'participant', 'mentioned'}.contains(role)) ||
        (delete && (personId != null || role != null)) || (!delete && personId == null && role == null)) {
      throw CommandRejected('not_found');
    }
    final card = await _card(cardId, expectedRevision, expectedRunId), source = await host.source(s, card);
    final selected = await resolvePersonTargets(s, source, card, targets);
    final signatures = await readPersonSignatures(s, cardId);
    final fields = <String, Object?>{if (personId != null) 'person_id': _person(signatures, personId), 'role': ?role};
    final id = await CommandJournal(s).record('overrideMention', cardId: cardId, expectedRevision: expectedRevision,
        args: {'targets': _jsonTargets(selected), 'fields': fields, 'delete': delete, 'expectedRunId': expectedRunId});
    for (final item in selected) {
      // 后续修改作废同一定位目标的 reset 标记，复用 origin/revoked_by 的 later_changes 链。
      for (final row in await matchingPersonOverrides(s, source, cardId, item.target)) {
        if (row['operation'] == 'reset') await CommandJournal(s).revoke(personOverrideTable, row['id'] as String, id);
      }
      await insertTargetOverride(s, id, cardId, item.target, expectedRevision, 'mention', item.anchor, delete ? 'delete' : 'set', fields);
    }
    await host.cardChanged(s, cardId);
    return id;
  });

  Future<String> addMention(String cardId, String eventKey, String personId, String role,
      {required int expectedRevision, required String expectedRunId}) => s.tx(() async {
    if (!const {'participant', 'mentioned'}.contains(role)) throw CommandRejected('not_found');
    final card = await _card(cardId, expectedRevision, expectedRunId), source = await host.source(s, card);
    final ordinal = source.evidenceKeys.indexOf(eventKey);
    if (ordinal < 0) throw CommandRejected('not_found');
    final person = _person(await readPersonSignatures(s, cardId), personId);
    final id = await CommandJournal(s).record('addMention', cardId: cardId, expectedRevision: expectedRevision,
        args: {'eventKey': eventKey, 'personId': person, 'role': role, 'expectedRunId': expectedRunId});
    final (start, end) = source.segments[ordinal];
    await insertTargetOverride(s, id, cardId, (eventKey: eventKey, selector: 'person:$person'), expectedRevision, 'mention_add',
        TextAnchor.at(card['content'] as String, start, end), 'add', {'person_id': person, 'role': role});
    await host.cardChanged(s, cardId);
    return id;
  });

  Future<String> resetOverrides(String cardId, List<MentionTarget> targets,
      {required int expectedRevision, required String expectedRunId}) => s.tx(() async {
    if (targets.isEmpty) throw CommandRejected('not_found');
    final card = await _card(cardId, expectedRevision, expectedRunId);
    final plan = await _resetPlan(card, targets);
    final id = await CommandJournal(s).record('resetOverrides', cardId: cardId, expectedRevision: expectedRevision,
        args: {'targets': _jsonTargets(plan.targets), 'expectedRunId': expectedRunId, 'clearedOverrideIds': plan.cleared.map((o) => o['id']).toList()});
    for (final row in plan.cleared) { await CommandJournal(s).revoke(personOverrideTable, row['id'] as String, id); }
    for (final item in plan.targets) {
      await insertTargetOverride(s, id, cardId, item.target, expectedRevision, 'mention', item.anchor, 'reset', const {});
    }
    for (final effect in plan.effects) {
      await CommandJournal(s).revoke(effect.table, effect.row[commandRowKey(effect.table)] as String, id);
    }
    await host.sharedChanged(s, cardId, plan.effects);
    return id;
  });

  /// kind：person_alias、拒绝规则 kind（如 not_a_person）、user_relation；key 为规范写法或关系键。
  Future<List<({String kind, String key})>> previewReset(String cardId, List<MentionTarget> targets) => s.tx(() async {
    if (targets.isEmpty) throw CommandRejected('not_found');
    final card = await _currentCard(cardId), plan = await _resetPlan(card, targets);
    final result = <({String kind, String key})>{};
    for (final effect in plan.effects) {
      result.add(switch (effect.table) {
        'person_aliases' => (kind: 'person_alias', key: effect.row['alias_norm'] as String),
        'rejection_rules' => (kind: effect.row['kind'] as String, key: effect.row['rule_key'] as String),
        _ => (kind: 'user_relation', key: effect.row['relation_key'] as String),
      });
    }
    return result.toList()..sort((a, b) => a.kind == b.kind ? a.key.compareTo(b.key) : a.kind.compareTo(b.kind));
  });

  List<Map<String, String>> _jsonTargets(List<PersonTarget> targets) => [for (final item in targets) {'eventKey': item.target.eventKey, 'selector': item.target.selector}];

  Future<({List<PersonTarget> targets, List<Row> cleared, List<RevokedRow> effects})> _resetPlan(Row card, List<MentionTarget> targets) async {
    final source = await host.source(s, card);
    final selected = await resolvePersonTargets(s, source, card, targets), cleared = <String, Row>{};
    for (final item in selected) {
      for (final row in await matchingPersonOverrides(s, source, card['id'] as String, item.target)) { cleared[row['id'] as String] = row; }
      if (item.target.selector.startsWith('add:')) {
        final added = await s.q("SELECT * FROM card_person_overrides WHERE id=? AND card_id=? AND target_kind='mention_add' AND revoked_utc_ms IS NULL", [item.target.selector.substring(4), card['id']]);
        for (final row in added) { cleared[row['id'] as String] = row; }
      }
    }
    final origins = {for (final o in cleared.values) if (o['origin_command_id'] != null) o['origin_command_id'] as String};
    final effects = <RevokedRow>[];
    if (origins.isNotEmpty) {
      final params = List.filled(origins.length, '?').join(',');
      for (final table in ['person_aliases', 'rejection_rules', 'user_relations']) {
        final active = table == 'user_relations' ? "state='active'" : 'revoked_utc_ms IS NULL';
        for (final row in await s.q('SELECT * FROM $table WHERE origin_command_id IN ($params) AND $active ORDER BY ${commandRowKey(table)}', origins.toList())) { effects.add((table: table, row: row)); }
      }
    }
    return (targets: selected, cleared: cleared.values.toList(), effects: effects);
  }

  String _person(PersonSignatures signatures, String id) {
    try { return signatures.finalPerson(id); } on StateError { throw CommandRejected('no_person'); }
  }
  Future<Row> _currentCard(String id) async {
    final rows = await s.q('SELECT * FROM cards WHERE id=?', [id]);
    if (rows.isEmpty) throw CommandRejected('not_found');
    final card = rows.single;
    if (card['deleted_utc_ms'] != null || card['current_run_id'] == null || card['projection_revision'] != card['revision']) throw CommandRejected('stale');
    return card;
  }
  Future<Row> _card(String id, int revision, String run) async {
    final card = await _currentCard(id);
    if (card['revision'] != revision || card['current_run_id'] != run) throw CommandRejected('stale');
    return card;
  }
}
