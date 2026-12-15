// S4（02 §5.3、06 §3.2/§6）：每次重建读取人工状态，不把人物解析固化到模型检查点。
import 'dart:convert';

import '../domain/generic_terms.dart';
import '../domain/identity.dart';
import '../../../infra/src/db/store.dart';
import 'binding_continuation.dart';
import 'card_people_source.dart';
import 'mention_overrides.dart';
import 'person_signatures.dart';

class _ObservedPerson {
  _ObservedPerson(this.key, this.alias, this.descriptor);
  final String key, alias, descriptor;
  final segments = <int>{};
  String? personId;
  String source = 'ai';
  List<String> candidates = [];
  String hint = ''; // v23：认人时模型对到的档案里的人（docs/person-knowledge-plan.md §2）
}

/// 按 [source] 和人工层求值；[persist] 时整卡重写人物结果与待确认，否则只求值、不写库（选目标、恢复预览）。在调用方的事务里执行。
Future<List<MentionDraft>> rebuildPeople(Store s, String cardId, CardPeopleSource source, {bool persist = true}) async {
  final (:content, :version, :wholeCard) = source;
  final (:input, evidenceKeys: eventKeys, segments: segmentSpans) = content;
  final segs = input.segmentTexts;
  final refs = {for (final p in input.refs) p.ref: p};
  final rejected = {
    for (final r in await s.q("SELECT rule_key FROM rejection_rules WHERE kind='not_a_person' AND revoked_utc_ms IS NULL"))
      r['rule_key'] as String,
  }; // not_a_person 永久有效，不看其它种类的 expires_utc_ms
  final observed = <String, _ObservedPerson>{};
  final mentions = <({int segment, String pending, String alias, String descriptor, String role, List<(int, int)> spans})>[];
  for (final o in input.occurrences.where((o) => o.origin == 'mention')) {
    final p = refs[o.ref];
    if (p == null) continue;
    final alias = p.surface, descriptor = p.descriptor, segment = o.segment;
    if (normalizePersonText(alias).isEmpty || isSelfOrPronoun(alias)) continue;
    final at = o.spans; // 旧格式（没有 spans）由调用方按称呼在段内找好
    if (at.isEmpty) continue;
    final key = pendingPersonKey(cardId, alias, descriptor);
    final seen = observed[key] ??= _ObservedPerson(key, alias, descriptor);
    seen.segments.add(segment);
    if (seen.hint.isEmpty) seen.hint = p.hint;
    mentions.add((segment: segment, pending: key, alias: alias, descriptor: descriptor, role: o.role!, spans: at));
  }
  // 大事/关系引用的人也参与 S4；即使模型漏了事件提及，仍能确认事实当事人。
  final factRefs = <(String, int)>[for (final o in input.occurrences.where((o) => o.origin == 'fact')) (o.ref, o.segment)];
  for (final (ref, segment) in factRefs) {
    final p = refs[ref];
    if (p == null || segment < 0 || segment >= segs.length) continue;
    final alias = p.surface, descriptor = p.descriptor;
    if (normalizePersonText(alias).isEmpty || isSelfOrPronoun(alias) || !segs[segment].contains(alias)) continue;
    final key = pendingPersonKey(cardId, alias, descriptor);
    (observed[key] ??= _ObservedPerson(key, alias, descriptor)).segments.add(segment);
  }

  final signatures = await readPersonSignatures(s, cardId, observedKeys: observed.keys.toSet());
  final people = signatures.people, bindings = signatures.bindings;
  if (wholeCard) {
    final spans = <String, ({String alias, Set<(int, int)> spans})>{};
    for (final m in mentions) {
      final offset = segmentSpans[m.segment].$1;
      (spans[m.pending] ??= (alias: m.alias, spans: {})).spans.addAll([for (final a in m.spans) (offset + a.$1, offset + a.$2)]);
    }
    bindings.addAll(await continueBindings(s, cardId, observed: spans, signatures: signatures, persist: persist));
  }
  String finalPerson(String id) => signatures.finalPerson(id);
  // 模型对到的人：还在（人删掉了不算——提示列不是外键；合并了归到合并后的人；不是"我"）才用；
  // 别名唯一对上了别人时信别名，没对上或对上好几个（其中有它）时用它
  final everyone = <String>{}, live = <String>{};
  for (final r in await s.q('SELECT id, merged_into, is_self FROM people')) {
    everyone.add(r['id'] as String);
    if (r['merged_into'] == null && r['is_self'] == 0) live.add(r['id'] as String);
  }
  String? hinted(_ObservedPerson p) {
    if (!everyone.contains(p.hint)) return null;
    final id = finalPerson(p.hint);
    if (!live.contains(id)) return null;
    return p.candidates.isEmpty || p.candidates.contains(id) ? id : null;
  }

  final aliases = await s.q('SELECT person_id, alias_norm, scope, context_person_id FROM person_aliases WHERE revoked_utc_ms IS NULL');
  List<String> candidates(_ObservedPerson p, Set<String> context, {required bool globalOnly}) {
    final found = <String>{};
    final generic = isGenericPersonTerm(p.alias);
    for (final a in aliases) {
      if (a['alias_norm'] != normalizePersonText(p.alias)) continue;
      if (a['scope'] == 'global') {
        if (generic) continue;
      } else {
        if (globalOnly || !context.contains(finalPerson(a['context_person_id'] as String))) continue;
      }
      found.add(finalPerson(a['person_id'] as String));
    }
    return found.toList()..sort();
  }

  List<MentionDraft> draftMentions() {
    // 对象按原始观察键去重，定位只用 alias_norm；相同写法的不同说明保留为多个对象。
    final drafts = <(int, String), MentionDraft>{};
    for (final m in mentions) {
      final p = observed[m.pending]!;
      final key = p.key;
      final draft = drafts.putIfAbsent((m.segment, key), () => MentionDraft(m.segment, p.key, p.personId, m.role, p.source, m.alias, m.descriptor,
          // 用户说过"不是人"的写法照旧挡掉（别名、绑定都不例外）；只有模型对到档案里的人（提示）时留下
          'alias:${normalizePersonText(m.alias)}', blocked: rejected.contains(normalizePersonText(m.alias)) && (p.personId == null || p.source == 'user')));
      draft.observedKeys.add(p.key);
      if (m.role == 'participant') draft.baseRole = 'participant';
      for (final a in m.spans) {
        if ((draft.spans[a.$1] ?? -1) < a.$2) draft.spans[a.$1] = a.$2;
      }
    }
    return drafts.values.toList();
  }

  var context = <String>{};
  final seedOf = <String, String>{};
  for (final p in observed.values) {
    final bound = bindings[p.key];
    if (bound != null) {
      p.personId = finalPerson(bound);
      p.source = 'user';
    } else if (!rejected.contains(normalizePersonText(p.alias))) {
      p.candidates = candidates(p, const {}, globalOnly: true);
      p.personId = p.candidates.length == 1 ? p.candidates.single : hinted(p);
    } else {
      p.personId = hinted(p); // 用户说过"不是人"的写法：只有模型对到档案里的人（如"对象"）时才算那个人
    }
    if (p.personId != null) {
      context.add(p.personId!);
      seedOf[p.key] = p.personId!;
    }
  }
  // S-D 已确定：with_context 不递归。仅用本卡 person_binding 和普通 global 唯一匹配作上下文快照，不让上下文别名互相证实。
  while (true) {
    for (final p in observed.values) {
      if (p.source == 'user' || rejected.contains(normalizePersonText(p.alias))) continue;
      p.candidates = candidates(p, context, globalOnly: false);
      p.personId = p.candidates.length == 1 ? p.candidates.single : hinted(p);
    }
    // 上下文别名有歧义，或 C7 删除/换走了人物时，都不能继续靠该人物触发别名。
    // 这里只预求值，不写 needs_review；上下文稳定后才正式求值并写回，避免临时结果污染人工层。
    final preview = draftMentions();
    await applyMentionOverrides(s, cardId, eventKeys, segmentSpans, preview, signatures, persistReview: false, wholeCard: wholeCard);
    final valid = {for (final m in preview) if (m.exists && m.personId != null && m.observedKeys.any((key) => seedOf[key] == m.personId)) m.personId!};
    final next = context.intersection(valid);
    if (next.length == context.length) break;
    context = next;
  }

  final effective = draftMentions();
  await applyMentionOverrides(s, cardId, eventKeys, segmentSpans, effective, signatures, persistReview: persist, wholeCard: wholeCard);
  if (!persist) return effective; // preview/reset 目标选择：只读取并求值，不重写任何投影或 needs_review。

  // 最终按当前人物合并：用户改过的对象优先，优先级相同时参与优先；位置、定位签名取并集。
  final grouped = <(int, String), ({String? personId, String? pending, String alias, String descriptor, String role, String source, bool edited, Set<String> selectors, Map<int, int> spans})>{};
  final unresolved = <String, Set<int>>{};
  for (final (ref, segment) in factRefs) {
    final p = refs[ref];
    if (p == null) continue;
    final key = pendingPersonKey(cardId, p.surface, p.descriptor), resolved = observed[key];
    if (resolved != null && resolved.personId == null && !rejected.contains(normalizePersonText(resolved.alias))) {
      (unresolved[key] ??= {}).add(segment);
    }
  }
  for (final m in effective) {
    if (!m.exists) continue;
    if (m.personId == null) (unresolved[m.pendingKey!] ??= {}).add(m.segment);
    final key = (m.segment, m.signature);
    final old = grouped[key];
    final spans = old?.spans ?? <int, int>{};
    for (final a in m.spans.entries) {
      // mention_spans 以起点为主键：同起点的别名范围取并集（最长终点）。
      if ((spans[a.key] ?? -1) < a.value) spans[a.key] = a.value;
    }
    grouped[key] = (
      personId: m.personId,
      pending: m.personId == null ? m.pendingKey : null,
      alias: old?.alias ?? m.alias,
      descriptor: old?.descriptor ?? m.descriptor,
      role: old == null ? m.role : old.edited != m.edited ? (m.edited ? m.role : old.role)
          : old.role == 'participant' || m.role == 'participant' ? 'participant' : 'mentioned',
      source: old?.source == 'user' || m.source == 'user' ? 'user' : 'ai',
      edited: old?.edited == true || m.edited,
      selectors: {...?old?.selectors, m.selector},
      spans: spans,
    );
  }
  // 卡级人物结果（people-plan S3）：整卡替换。
  await s.x('DELETE FROM card_people WHERE card_id=?', [cardId]);
  for (final entry in grouped.entries) {
    final m = entry.value, id = s.newId(), segment = entry.key.$1, range = segmentSpans[segment];
    final starts = m.spans.keys.toList()..sort();
    await s.x(
        'INSERT INTO card_people (id, card_id, card_revision, observation_id, segment, segment_start, segment_end, evidence_key, person_id, pending_key, '
        'role, surface, descriptor, source, selectors, spans_json) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)',
        [id, cardId, version.revision, version.observationId, segment, range.$1, range.$2, eventKeys[segment], m.personId, m.pending,
          m.role, m.alias, m.descriptor, m.source, jsonEncode(m.selectors.toList()..sort()),
          jsonEncode([for (final at in starts) [range.$1 + at, range.$1 + m.spans[at]!]])]);
  }

  final generated = <String>{};
  for (final p in observed.values) {
    final remaining = unresolved[p.key];
    if (remaining == null) continue;
    p.segments..clear()..addAll(remaining);
    final dedupe = 'person:${p.key}';
    generated.add(dedupe);
    await _upsertPending(s, cardId, version, p, segs, people);
  }
  // 仅处理本切片负责的两种待确认，不触碰其它切片的 open 行及任何已处理历史。
  for (final row in await s.q("SELECT id, dedupe_key FROM pending_confirmations WHERE card_id=? AND kind IN ('new_person','person_choice') AND state='open'", [cardId])) {
    if (!generated.contains(row['dedupe_key'])) {
      await s.x("UPDATE pending_confirmations SET state='expired', resolved_utc_ms=? WHERE id=?", [s.now, row['id']]);
    }
  }
  return effective;
}

/// 人物待确认的 payload_json（new_person/person_choice 共用）：
/// card_id:String, card_revision:int, generation:int, observation_id:String, pending_person_key:String,
/// alias:String（原写法）, alias_norm:String, descriptor:String, descriptor_norm:String,
/// segment_text:String（首次所在段）, `segment_texts:List<String>`（全部所在段，按段序）,
/// `candidates:List<{person_id:String, display_name:String}>`（new_person 时为空）,
/// is_generic:bool。版本与代际也同时写到表列；确认时与观察标识一起核对。
Future<void> _upsertPending(Store s, String cardId, PeopleVersion version, _ObservedPerson p, List<String> segments, Map<String, Row> people) async {
  final key = 'person:${p.key}';
  final existing = await s.q('SELECT id, state FROM pending_confirmations WHERE dedupe_key=?', [key]);
  if (existing.isNotEmpty && !const {'open', 'expired'}.contains(existing.single['state'])) return;
  final ordinal = p.segments.toList()..sort();
  final payload = jsonEncode({
    'card_id': cardId, 'card_revision': version.revision, 'generation': version.generation, 'observation_id': version.observationId,
    'pending_person_key': p.key, 'alias': p.alias, 'alias_norm': normalizePersonText(p.alias),
    'descriptor': p.descriptor, 'descriptor_norm': normalizePersonText(p.descriptor),
    'segment_text': segments[ordinal.first], 'segment_texts': [for (final i in ordinal) segments[i]],
    'candidates': [for (final id in p.candidates) {'person_id': id, 'display_name': people[id]!['display_name']}],
    'is_generic': isGenericPersonTerm(p.alias),
  });
  final kind = p.candidates.isEmpty ? 'new_person' : 'person_choice';
  if (existing.isEmpty) {
    await s.x(
        "INSERT INTO pending_confirmations (id, kind, dedupe_key, card_id, card_revision, generation, payload_json, state, created_utc_ms) VALUES (?, ?, ?, ?, ?, ?, ?, 'open', ?)",
        [s.newId(), kind, key, cardId, version.revision, version.generation, payload, s.now]);
  } else {
    await s.x("UPDATE pending_confirmations SET kind=?, payload_json=?, card_revision=?, generation=?, state='open', resolved_utc_ms=NULL WHERE id=?",
        [kind, payload, version.revision, version.generation, existing.single['id']]);
  }
}
