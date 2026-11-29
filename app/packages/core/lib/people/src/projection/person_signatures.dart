import 'dart:convert';

import '../../../infra/src/db/store.dart';

/// 06 §3.2 v1.6：先折叠 pending 绑定，再沿合并链算当前人物；不用于提及对象定位。
class PersonSignatures {
  PersonSignatures(this.people, this.bindings);
  final Map<String, Row> people;
  final Map<String, String?> bindings;

  String finalPerson(String id) {
    final visited = <String>{};
    while (true) {
      if (!visited.add(id)) throw StateError('人物合并链存在环：$id');
      final p = people[id];
      if (p == null) throw StateError('人物绑定/别名引用了不存在的人物：$id');
      final next = p['merged_into'] as String?;
      if (next == null) return id;
      id = next;
    }
  }

}

Future<PersonSignatures> readPersonSignatures(Store s, String cardId, {Set<String>? observedKeys}) async {
  final people = {for (final p in await s.q('SELECT id, display_name, merged_into FROM people')) p['id'] as String: p};
  final bindings = <String, String?>{};
  for (final o in await s.q(
      "SELECT target_signature, operation, value_json FROM card_person_overrides WHERE card_id=? AND target_kind='person_binding' "
      "AND revoked_utc_ms IS NULL AND remap_state IN ('ok','remapped') ORDER BY created_utc_ms, id", [cardId])) {
    final signature = o['target_signature'] as String;
    if (!signature.startsWith('pending:')) continue;
    final key = signature.substring(8);
    if (observedKeys != null && !observedKeys.contains(key)) continue;
    switch (o['operation']) {
      case 'delete':
      case 'reset':
        bindings[key] = null;
      case 'set':
        final value = jsonDecode(o['value_json'] as String) as Map;
        if (value['person_id'] is String) bindings[key] = value['person_id'] as String;
    }
  }
  return PersonSignatures(people, bindings);
}
