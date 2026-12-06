// 人物纠正命令（docs/people-plan.md S4）：改提及、补人、恢复、恢复预览、丢弃找不到位置的修改。
// 目标按卡级人物结果核对；求值与重建用同一份认人来源（currentCardPeople），人工层写进 card_person_overrides。
import 'dart:convert';

import '../../../base/src/text/text_mapping.dart';
import '../../../infra/src/commands/command_log.dart';
import '../../../infra/src/db/store.dart';
import '../projection/card_people_rebuild.dart';
import '../projection/card_people_source.dart';
import '../projection/mention_overrides.dart';
import '../projection/people.dart';
import '../projection/person_signatures.dart';
import 'person_overrides.dart';

/// 纠正目标：证据键（每段一个，不透明）+ 定位签名（card_people.selectors 里的一项）。
typedef MentionTarget = ({String eventKey, String selector});

/// 核对过的目标：锚点取这个人在段里的第一处位置（人工补的人没有位置时取整段）。
typedef PersonTarget = ({MentionTarget target, TextAnchor anchor, MentionDraft object});

/// 核对目标：证据键属于当前卡、签名在卡级人物结果里、按当前人工层求值后唯一且仍存在；否则 not_found。
Future<List<PersonTarget>> resolvePersonTargets(Store s, CardPeopleSource source, Row card, List<MentionTarget> targets) async {
  final cardId = card['id'] as String, keys = source.content.evidenceKeys, segs = source.content.segments;
  for (final target in targets.toSet()) {
    if (!keys.contains(target.eventKey)) throw CommandRejected('not_found');
  }
  final objects = await rebuildPeople(s, cardId, source, persist: false);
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
  final keys = source.content.evidenceKeys, segments = source.content.segments, ordinal = keys.indexOf(target.eventKey);
  return [for (final row in await s.q("SELECT * FROM card_person_overrides WHERE card_id=? AND target_kind='mention' AND target_signature=? AND revoked_utc_ms IS NULL ORDER BY created_utc_ms,id", [cardId, target.selector]))
    if (mentionOverrideSegment(row, keys, segments) == ordinal || (mentionOverrideSegment(row, keys, segments) == null && row['event_key'] == target.eventKey)) row];
}

/// 写一条人物覆盖（锚点、证据键与签名取自目标）。
Future<void> insertTargetOverride(Store s, String command, String cardId, MentionTarget target, int revision, String kind, TextAnchor anchor, String operation, Map fields) =>
    insertPersonOverride(s, command, cardId: cardId, baseRevision: revision, kind: kind, eventKey: target.eventKey, signature: target.selector,
        anchor: anchor, operation: operation, value: fields);

class PersonCorrectionCommands {
  PersonCorrectionCommands(this.s);
  final Store s;

  Future<String> overrideMention(String cardId, List<MentionTarget> targets,
      {String? personId, String? role, bool delete = false, required PeopleVersion expected}) => s.tx(() async {
    if (targets.isEmpty) throw CommandRejected('not_found');
    if ((role != null && !const {'participant', 'mentioned'}.contains(role)) ||
        (delete && (personId != null || role != null)) || (!delete && personId == null && role == null)) {
      throw CommandRejected('not_found');
    }
    final (card, source) = await _card(cardId, expected);
    final selected = await resolvePersonTargets(s, source, card, targets);
    final signatures = await readPersonSignatures(s, cardId);
    final fields = <String, Object?>{if (personId != null) 'person_id': _person(signatures, personId), 'role': ?role};
    final id = await CommandJournal(s).record('overrideMention', cardId: cardId, expectedRevision: expected.revision,
        args: {'targets': _jsonTargets(selected), 'fields': fields, 'delete': delete, ..._jsonVersion(expected)});
    for (final item in selected) {
      // 后续修改作废同一定位目标的 reset 标记，复用 origin/revoked_by 的 later_changes 链。
      for (final row in await matchingPersonOverrides(s, source, cardId, item.target)) {
        if (row['operation'] == 'reset') await CommandJournal(s).revoke(personOverrideTable, row['id'] as String, id);
      }
      await insertTargetOverride(s, id, cardId, item.target, expected.revision, 'mention', item.anchor, delete ? 'delete' : 'set', fields);
    }
    await rebuildCardPeople(s, cardId);
    return id;
  });

  Future<String> addMention(String cardId, String eventKey, String personId, String role,
      {required PeopleVersion expected}) => s.tx(() async {
    if (!const {'participant', 'mentioned'}.contains(role)) throw CommandRejected('not_found');
    final (card, source) = await _card(cardId, expected);
    final ordinal = source.content.evidenceKeys.indexOf(eventKey);
    if (ordinal < 0) throw CommandRejected('not_found');
    final person = _person(await readPersonSignatures(s, cardId), personId);
    final id = await CommandJournal(s).record('addMention', cardId: cardId, expectedRevision: expected.revision,
        args: {'eventKey': eventKey, 'personId': person, 'role': role, ..._jsonVersion(expected)});
    final (start, end) = source.content.segments[ordinal];
    await insertTargetOverride(s, id, cardId, (eventKey: eventKey, selector: 'person:$person'), expected.revision, 'mention_add',
        TextAnchor.at(card['content'] as String, start, end), 'add', {'person_id': person, 'role': role});
    await rebuildCardPeople(s, cardId);
    return id;
  });

  Future<String> resetOverrides(String cardId, List<MentionTarget> targets,
      {required PeopleVersion expected}) => s.tx(() async {
    if (targets.isEmpty) throw CommandRejected('not_found');
    final (card, source) = await _card(cardId, expected);
    final plan = await _resetPlan(card, source, targets);
    final id = await CommandJournal(s).record('resetOverrides', cardId: cardId, expectedRevision: expected.revision,
        args: {'targets': _jsonTargets(plan.targets), ..._jsonVersion(expected), 'clearedOverrideIds': plan.cleared.map((o) => o['id']).toList()});
    for (final row in plan.cleared) { await CommandJournal(s).revoke(personOverrideTable, row['id'] as String, id); }
    for (final item in plan.targets) {
      await insertTargetOverride(s, id, cardId, item.target, expected.revision, 'mention', item.anchor, 'reset', const {});
    }
    final affected = AffectedPeopleCards()..cards.add(cardId);
    for (final effect in plan.effects) {
      await CommandJournal(s).revoke(effect.table, effect.row[commandRowKey(effect.table)] as String, id);
      affected.collect(effect.table, effect.row);
    }
    await affected.rebuild(s);
    return id;
  });

  /// 丢弃"找不到位置的修改"：只作废指定的几条，不连带同来源的别名、规则，也不要求这张卡现在有有效的识别结果。
  Future<String> discardOverride(String cardId, List<String> overrideIds) => s.tx(() async {
    if (overrideIds.isEmpty) throw CommandRejected('not_found');
    final cards = await s.q('SELECT revision FROM cards WHERE id=? AND deleted_utc_ms IS NULL', [cardId]);
    if (cards.isEmpty) throw CommandRejected('stale');
    final ids = overrideIds.toSet().toList();
    for (final id in ids) {
      if ((await s.q('SELECT 1 FROM card_person_overrides WHERE id=? AND card_id=? AND revoked_utc_ms IS NULL', [id, cardId])).isEmpty) {
        throw CommandRejected('stale');
      }
    }
    final command = await CommandJournal(s).record('discardOverride', cardId: cardId, expectedRevision: cards.single['revision'] as int,
        args: {'overrideIds': ids});
    for (final id in ids) { await CommandJournal(s).revoke(personOverrideTable, id, command); }
    await rebuildCardPeople(s, cardId);
    return command;
  });

  /// kind：person_alias、拒绝规则 kind（如 not_a_person）、user_relation；key 为规范写法或关系键。
  Future<List<({String kind, String key})>> previewReset(String cardId, List<MentionTarget> targets) => s.tx(() async {
    if (targets.isEmpty) throw CommandRejected('not_found');
    final (card, source) = await _currentCard(cardId);
    final plan = await _resetPlan(card, source, targets);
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

  Map<String, Object?> _jsonVersion(PeopleVersion v) => {'observationId': v.observationId, 'generation': v.generation};

  Future<({List<PersonTarget> targets, List<Row> cleared, List<RevokedRow> effects})> _resetPlan(
      Row card, CardPeopleSource source, List<MentionTarget> targets) async {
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
  Future<(Row, CardPeopleSource)> _currentCard(String id) async {
    final card = (await s.q('SELECT * FROM cards WHERE id=?', [id])).firstOrNull ?? (throw CommandRejected('not_found'));
    return (card, await currentCardPeople(s, card) ?? (throw CommandRejected('stale')));
  }

  Future<(Row, CardPeopleSource)> _card(String id, PeopleVersion expected) async {
    final current = await _currentCard(id);
    if (current.$2.version != expected) throw CommandRejected('stale');
    return current;
  }
}
