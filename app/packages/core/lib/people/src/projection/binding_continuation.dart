// 绑定延续（docs/extraction-retire-plan.md §3.5）：待确认键由卡片、称呼和说明算出，模型这次多写或少写了说明，键就变了，
// 在这张卡上确认过的绑定会对不上。只在整卡一段的来源上使用；只可能改 remap_state，签名、值、作废链都不动。
import 'dart:convert';

import '../../../infra/src/db/store.dart';
import '../domain/identity.dart';
import 'person_signatures.dart';

/// 这次观察到的人：称呼与全部位置（卡片坐标），按待确认键索引。
typedef ObservedSpans = Map<String, ({String alias, Set<(int, int)> spans})>;

/// 返回要补上的绑定 {这次的键: 人物}。不能确定的标成待复核（[persist] 为 false 时只求值、不写）。
Future<Map<String, String>> continueBindings(Store s, String cardId,
    {required ObservedSpans observed, required PersonSignatures signatures, required bool persist}) async {
  // 1. 先按原来的键折叠（与 readPersonSignatures 同一规则），只留结果是"绑定到某人"、而这次没观察到的键
  final rows = <String, List<Row>>{}, result = <String, Row?>{};
  for (final o in await s.q(
      'SELECT id, target_signature, operation, value_json, anchor_start, anchor_end, anchor_text FROM card_person_overrides '
      "WHERE card_id=? AND target_kind='person_binding' AND revoked_utc_ms IS NULL AND remap_state IN ('ok','remapped') ORDER BY created_utc_ms, id", [cardId])) {
    final signature = o['target_signature'] as String;
    if (!signature.startsWith('pending:')) continue;
    final key = signature.substring(8);
    (rows[key] ??= []).add(o);
    if (o['operation'] != 'set') {
      result[key] = null;
    } else if (_person(o) != null) {
      result[key] = o;
    }
  }
  final left = {for (final MapEntry(:key, :value) in result.entries) if (value != null && !observed.containsKey(key)) key: value};
  if (left.isEmpty) return const {};

  // 键是哈希，推不出称呼；确认时的待确认记录一直保留，里面有原来的称呼
  final aliases = {
    for (final p in await s.q("SELECT dedupe_key, payload_json FROM pending_confirmations WHERE card_id=? AND kind IN ('new_person','person_choice')", [cardId]))
      if ((jsonDecode(p['payload_json'] as String) as Map)['alias'] case final String alias)
        if ((p['dedupe_key'] as String).startsWith('person:')) (p['dedupe_key'] as String).substring(7): normalizePersonText(alias),
  };

  final review = <String>{}, claims = <String, List<String>>{};
  for (final MapEntry(key: key, value: o) in left.entries) {
    final alias = aliases[key], start = o['anchor_start'], end = o['anchor_end'];
    // 2. 只有精确锚点（锚点原文就是称呼本身）能延续；整段锚点、空锚点、找不到称呼的保留，标成待复核
    if (alias == null || start is! int || end is! int || normalizePersonText(o['anchor_text'] as String) != alias) {
      review.add(key);
      continue;
    }
    // 3. 候选：称呼相同、自己没有绑定过（清除过也算有过决定）、有一处位置正好等于锚点
    final candidates = [
      for (final MapEntry(key: k, value: p) in observed.entries)
        if (normalizePersonText(p.alias) == alias && !signatures.bindings.containsKey(k) && p.spans.contains((start, end))) k,
    ];
    if (candidates.length > 1) review.add(key);
    if (candidates.length == 1) (claims[candidates.single] ??= []).add(key);
    // 一个都没有：这次没认出来，绑定原样保留，以后认出来再生效
  }
  final continued = <String, String>{};
  for (final MapEntry(key: candidate, value: keys) in claims.entries) {
    final people = {for (final key in keys) signatures.finalPerson(_person(left[key]!)!)};
    // 4. 多条绑定指向不同的人：不猜
    if (people.length == 1) {
      continued[candidate] = people.single;
    } else {
      review.addAll(keys);
    }
  }
  if (persist) {
    for (final key in review) {
      // 这个键的全部有效行一起标：只标最后一条的话，下次会折叠到更早的一条，把用户已经改掉的绑定又翻出来
      for (final o in rows[key]!) {
        await s.x("UPDATE card_person_overrides SET remap_state='needs_review' WHERE id=?", [o['id']]);
      }
    }
  }
  return continued;
}

String? _person(Row o) => (jsonDecode(o['value_json'] as String) as Map)['person_id'] as String?;
