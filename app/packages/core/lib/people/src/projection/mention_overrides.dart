import 'dart:convert';

import '../../../infra/src/db/store.dart';
import 'person_signatures.dart';

/// v1.6：对象的定位签名不随人物、角色、拒绝、删除变化；不同说明的 AI 观察仍是不同对象。
class MentionDraft {
  MentionDraft(this.segment, this.pendingKey, this.basePerson, this.baseRole, this.baseSource, this.alias, this.descriptor,
      this.selector, {this.added = false, this.blocked = false}) {
    if (pendingKey != null) observedKeys.add(pendingKey!);
  }
  final int segment;
  final String? pendingKey, basePerson;
  String baseRole;
  final String baseSource, alias, descriptor, selector;
  final bool added, blocked;
  final observedKeys = <String>{};
  final spans = <int, int>{};
  final fields = <String, Object?>{};
  bool removed = false;
  String? get personId => fields['person_id'] as String? ?? basePerson;
  String get role => fields['role'] as String? ?? baseRole;
  bool get edited => added || fields.isNotEmpty;
  String get source => edited ? 'user' : baseSource;
  bool get exists => !blocked && !removed;
  String get signature => personId == null ? 'pending:$pendingKey' : 'person:$personId';
}

Future<void> applyMentionOverrides(Store s, String cardId, List<String> eventKeys, List<(int, int)> segments,
    List<MentionDraft> mentions, PersonSignatures signatures, {bool persistReview = true, bool wholeCard = false}) async {
  final overrides = await s.q(
      "SELECT * FROM card_person_overrides WHERE card_id=? AND target_kind IN ('mention','mention_add') AND revoked_utc_ms IS NULL "
      "AND remap_state IN ('ok','remapped') ORDER BY created_utc_ms, id", [cardId]);
  for (final o in overrides) {
    if (o['operation'] == 'reset') continue; // 清除已由作废实现；reset 标记不创建对象、不参加匹配。
    // 多段老卡上只针对其中一段的纠正：换成整卡一段后一律待复核，不放大到整张卡（extraction-retire-plan §7）。
    // 每次重建都检查，撤销恢复成 ok 的旧纠正也绕不过去
    if (wholeCard && o['target_kind'] == 'mention' && o['segment_local'] == 1) {
      if (persistReview) await s.x("UPDATE card_person_overrides SET remap_state='needs_review' WHERE id=?", [o['id']]);
      continue;
    }
    final segment = mentionOverrideSegment(o, eventKeys, segments);
    final matches = [for (final m in mentions) if (m.segment == segment && m.selector == o['target_signature']) m];
    if (segment == null || (o['target_kind'] == 'mention' && matches.length != 1)) {
      if (persistReview) await s.x("UPDATE card_person_overrides SET remap_state='needs_review' WHERE id=? AND remap_state IN ('ok','remapped')", [o['id']]);
      continue;
    }
    MentionDraft target;
    if (o['target_kind'] == 'mention_add') {
      final content = o['target_signature'] as String;
      if (!content.startsWith('person:')) throw StateError('补人覆盖没有有效人物：$content');
      final personId = signatures.finalPerson(content.substring(7));
      target = MentionDraft(segment, null, personId, 'mentioned', 'user', signatures.people[personId]!['display_name'] as String,
          '', 'add:${o['id']}', added: true);
      mentions.add(target); // 每条补人覆盖总是新建；同人只在最终输出合并。
    } else {
      target = matches.single; // 包括被拒绝/删除的对象，定位不受输出状态影响。
    }
    switch (o['operation']) {
      case 'delete':
        target.removed = true;
      case 'set':
      case 'add':
        final fields = (jsonDecode(o['value_json'] as String) as Map).cast<String, Object?>();
        if (fields.containsKey('person_id')) fields['person_id'] = signatures.finalPerson(fields['person_id'] as String);
        if (fields['role'] != null && !const {'participant', 'mentioned'}.contains(fields['role'])) throw StateError('提及覆盖角色无效');
        target.removed = false;
        target.fields.addAll(fields);
    }
  }
}

int? mentionOverrideSegment(Row o, List<String> eventKeys, List<(int, int)> segments) {
  if (o['anchor_start'] is int && o['anchor_end'] is int) {
    final start = o['anchor_start'] as int, end = o['anchor_end'] as int;
    final matches = [for (var i = 0; i < segments.length; i++) if (segments[i].$1 <= start && segments[i].$2 >= end) i];
    return matches.length == 1 ? matches.single : null;
  }
  final i = eventKeys.indexOf(o['event_key'] as String? ?? '');
  return i >= 0 ? i : null;
}
