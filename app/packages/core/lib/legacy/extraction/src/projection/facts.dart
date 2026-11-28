// S5（06 §2.3/§6.3）：从本轮观察、S3 时间、S4 人物与人工拒绝重建事实；身份不随投影删除。
import 'dart:convert';

import 'package:diff_match_patch/diff_match_patch.dart';

import '../../../../people/src/domain/identity.dart';
import '../../../../infra/src/db/store.dart';
import 'temporal.dart';

Future<void> rebuildFacts(Store s, Row card, Map extract, Map time, List<String> eventKeys, List<(int, int)> spans,
    Map<String, ({String? personId, String pendingKey})> people) async {
  final cardId = card['id'] as String;
  final old = await s.q('SELECT * FROM fact_identities WHERE card_id=? ORDER BY created_utc_ms, fact_key', [cardId]);
  final generated = <String>{};
  final deleted = {
    for (final o in await s.q("SELECT fact_key FROM user_overrides WHERE card_id=? AND target_kind IN ('milestone','relation') "
        "AND operation='delete' AND revoked_utc_ms IS NULL AND remap_state IN ('ok','remapped')", [cardId])) o['fact_key'],
  };
  final rejected = {
    for (final r in await s.q("SELECT kind, rule_key FROM rejection_rules WHERE kind IN ('milestone','relation') AND revoked_utc_ms IS NULL"))
      (r['kind'] as String, r['rule_key'] as String),
  };
  final refs = {for (final p in (extract['people'] as List).cast<Map>()) p['ref'] as String: p};
  final times = {for (final t in (time['events'] as List).cast<Map>()) t['segment'] as int: t};
  final exactMilestones = <String>{};

  Future<({String key, String signature})> identity(String kind, String signature, {String? titlePrefix, int? ordinal}) async {
    var found = old.where((r) => r['kind'] == kind && r['signature'] == signature && !generated.contains(r['fact_key'])).firstOrNull;
    // 06 §2.3：标题相似度 >= 0.6 且唯一对应时，保留创建时签名；不改写历史拒绝键。
    if (found == null && titlePrefix != null) {
      final suffix = '|$ordinal', title = signature.substring(titlePrefix.length, signature.length - suffix.length);
      final candidates = old.where((r) {
        if (r['kind'] != kind || generated.contains(r['fact_key']) || exactMilestones.contains(r['signature'])) return false;
        final previous = r['signature'] as String;
        if (!previous.startsWith(titlePrefix) || !previous.endsWith(suffix)) return false;
        final before = previous.substring(titlePrefix.length, previous.length - suffix.length);
        final length = before.length > title.length ? before.length : title.length;
        final dmp = DiffMatchPatch();
        return length == 0 || 1 - dmp.diff_levenshtein(dmp.diff(before, title)) / length >= .6;
      }).toList();
      if (candidates.length == 1) found = candidates.single;
    }
    if (found == null && titlePrefix != null) {
      // 切段后来源事件可能变化；只在当事人写法集合+标题唯一对应时跨事件复用。
      // 去掉首部 event_key 和末尾序号，仍保留 JSON 写法集合的边界，不改写创建时签名。
      final content = signature.substring(signature.indexOf('|') + 1, signature.lastIndexOf('|'));
      final candidates = old.where((r) {
        if (r['kind'] != kind || generated.contains(r['fact_key']) || exactMilestones.contains(r['signature'])) return false;
        final previous = r['signature'] as String, start = previous.indexOf('|'), end = previous.lastIndexOf('|');
        return start >= 0 && end > start && previous.substring(start + 1, end) == content;
      }).toList();
      if (candidates.length == 1) found = candidates.single;
    }
    final key = found?['fact_key'] as String? ?? s.newId();
    if (found == null) {
      await s.x("INSERT INTO fact_identities (fact_key, kind, card_id, signature, state, created_utc_ms) VALUES (?, ?, ?, ?, 'active', ?)",
          [key, kind, cardId, signature, s.now]);
    } else {
      signature = found['signature'] as String;
      await s.x("UPDATE fact_identities SET state='active' WHERE fact_key=? AND state<>'active'", [key]);
    }
    generated.add(key);
    return (key: key, signature: signature);
  }

  final groups = <String, List<({Map milestone, Map? when, int index, String prefix})>>{};
  final milestones = (extract['milestones'] as List).cast<Map>();
  for (var index = 0; index < milestones.length; index++) {
    final m = milestones[index];
    final persons = (m['persons'] as List).cast<String>(), segment = m['segment'] as int;
    if (segment < 0 || segment >= eventKeys.length || persons.isEmpty || persons.any((p) => !people.containsKey(p))) continue;
    final names = {for (final ref in persons) normalizePersonText(refs[ref]!['surface'] as String)}.toList()..sort();
    final title = normalizePersonText(m['title'] as String), source = eventKeys[segment];
    final when = ((times[segment]?['mentions'] as List?) ?? const []).cast<Map>()
        .where((t) => t['target'] == m['ref'] && t['role'] == 'when').firstOrNull;
    final prefix = '$source|${jsonEncode(names)}|', group = '$prefix$title';
    (groups[group] ??= []).add((milestone: m, when: when, index: index, prefix: prefix));
  }
  final duplicateMilestones = <String>{};
  for (final group in groups.entries) {
    // 同组先按 when 的起点排序（无时间排最后），再按原数组顺序打破平局，随后分配 n。
    group.value.sort((a, b) {
      final startA = a.when?['start_utc_ms'] as int?, startB = b.when?['start_utc_ms'] as int?;
      final timeOrder = startA == null ? (startB == null ? 0 : 1) : startB == null ? -1 : startA.compareTo(startB);
      return timeOrder != 0 ? timeOrder : a.index.compareTo(b.index);
    });
    group.value.removeWhere((item) {
      final when = item.when;
      return when?['status'] == 'resolved' &&
          !duplicateMilestones.add(jsonEncode([group.key, when!['start_utc_ms'], when['end_utc_ms'], when['precision']]));
    });
    for (var n = 1; n <= group.value.length; n++) { exactMilestones.add('${group.key}|$n'); }
  }
  // 先为本轮的精确对应保留身份，避免前面的相似匹配抢走后面还会精确命中的 key。
  for (final group in groups.entries) {
    var n = 0;
    for (final item in group.value) {
      final m = item.milestone, when = item.when, segment = m['segment'] as int;
      final persons = (m['persons'] as List).cast<String>(), source = eventKeys[segment];
      n++;
      final fact = await identity('milestone', '${group.key}|$n', titlePrefix: item.prefix, ordinal: n);
      if (deleted.contains(fact.key) || rejected.contains(('milestone', fact.signature))) continue;
      await s.x("INSERT INTO milestones (fact_key, title, at_start_utc_ms, at_end_utc_ms, at_precision, at_status, status, source_event_key) "
          "VALUES (?, ?, ?, ?, ?, ?, 'candidate', ?)",
          [fact.key, m['title'], when?['start_utc_ms'], when?['end_utc_ms'], when?['precision'], when?['status'], source]);
      final participants = <String>{};
      for (final ref in persons) {
        final p = people[ref]!;
        if (!participants.add(p.personId ?? p.pendingKey)) continue;
        await s.x('INSERT INTO milestone_people (fact_key, person_id, pending_person_key) VALUES (?, ?, ?)',
            [fact.key, p.personId, p.personId == null ? p.pendingKey : null]);
      }
      for (final mention in ((times[segment]?['mentions'] as List?) ?? const []).cast<Map>()) {
        if (mention['target'] == m['ref']) {
          await projectTemporalMention(s, source, spans[segment].$1, mention, time['rules_version'] as String, factKey: fact.key);
        }
      }
    }
  }

  final relationSignatures = <String>{};
  for (final r in (extract['relations'] as List).cast<Map>()) {
    var a = people[r['a']]?.personId, b = people[r['b']]?.personId;
    final segment = r['segment'] as int;
    if (a == null || b == null || a == b || segment < 0 || segment >= eventKeys.length) continue;
    final directed = const {'teacher_student', 'superior_subordinate'}.contains(r['kind']) ? 1 : 0;
    if (directed == 0 && a.compareTo(b) > 0) { final swap = a; a = b; b = swap; }
    final signature = '$a|$b|${r['kind']}|$directed|${r['period']}';
    if (!relationSignatures.add(signature)) continue;
    final fact = await identity('relation', signature);
    if (deleted.contains(fact.key) || rejected.contains(('relation', fact.signature))) continue;
    await s.x('INSERT INTO relations (fact_key, a_person_id, b_person_id, kind, directed, period, basis, source_event_key) VALUES (?, ?, ?, ?, ?, ?, ?, ?)',
        [fact.key, a, b, r['kind'], directed, r['period'], r['basis'], eventKeys[segment]]);
  }
  for (final r in old) {
    if (!generated.contains(r['fact_key'])) await s.x("UPDATE fact_identities SET state='retired' WHERE fact_key=? AND state<>'retired'", [r['fact_key']]);
  }
}
