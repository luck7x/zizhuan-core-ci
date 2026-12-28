import 'dart:convert';

import 'package:characters/characters.dart';

import '../commands/person_profiles.dart' show readPersonFields, genderLabel, defaultLabels;
import '../../../base/src/content_hash.dart';
import '../../../infra/src/db/store.dart';
import '../read/current_people.dart';
import '../read/person_clauses.dart';

class PersonInfoContext {
  PersonInfoContext(this.personId, this.input, this.allEventKeys, this.hash);
  final String personId, hash;
  final Map<String, Object?> input;
  final Set<String> allEventKeys;
}

Future<PersonInfoContext?> readPersonInfoContext(
  Store s,
  String personId,
) async {
  final people = await s.q(
    'SELECT display_name FROM people WHERE id=? AND is_self=0 AND archived_utc_ms IS NULL AND merged_into IS NULL',
    [personId],
  );
  if (people.isEmpty) return null;
  final observations = await s.q(
    'SELECT m.evidence_key,m.card_id,m.card_revision,m.observation_id,m.segment_start,m.segment_end,m.spans_json,st.source AS people_source,'
    'c.content,m.surface,m.descriptor FROM $currentPeopleSql WHERE m.person_id=? ORDER BY c.input_utc_ms DESC,m.card_id,m.segment,m.surface',
    [personId],
  );
  final seen = <String>{},
      evidence = <Map<String, Object?>>[],
      sources = <Object?>[];
  for (final row in observations) {
    final key = row['evidence_key'] as String;
    if (!seen.add(key)) continue;
    if (evidence.length >= 30) continue;
    final content = row['content'] as String;
    evidence.add({
      'card_id': row['card_id'],
      // 老卡给那一段；整卡一段时只给提到这个人的小句（人工补的人没有位置，给全文）
      'text': row['people_source'] == 'day_people'
          ? personClauses(content, (jsonDecode(row['spans_json'] as String) as List).cast<List>()) ?? content
          : content.substring(row['segment_start'] as int, row['segment_end'] as int),
      'surface': row['surface'],
      'descriptor': row['descriptor'],
    });
    sources.add([key, row['card_revision'], row['observation_id']]);
  }
  final fields = await readPersonFields(s, personId);
  final input = <String, Object?>{
    'target': people.single['display_name'],
    'fields': [
      for (final f in fields) {'label': f.label, 'value': f.value},
    ],
    'evidence': evidence,
  };
  return PersonInfoContext(
    personId,
    input,
    seen,
    contentHash(jsonEncode([input, sources, seen.toList()..sort()])),
  );
}

Future<Set<String>> personInfoSeen(Store s, String personId) async {
  final rows = await s.q('SELECT value_json FROM settings WHERE name=?', [
    'person_info_seen:$personId',
  ]);
  return rows.isEmpty
      ? <String>{}
      : (jsonDecode(rows.single['value_json'] as String) as List)
            .cast<String>()
            .toSet();
}

List<({String label, String value, String cardId, String quote})>
validatedPersonInfoSuggestions(PersonInfoContext context, List<Map> proposed) {
  final existing = (context.input['fields'] as List).cast<Map>();
  final evidence = (context.input['evidence'] as List).cast<Map>();
  final result =
      <({String label, String value, String cardId, String quote})>[];
  final values = <String>{
    for (final field in existing) jsonEncode([field['label'], field['value']]),
  };
  for (final row in proposed) {
    if (row['label'] is! String ||
        row['value'] is! String ||
        row['card_id'] is! String ||
        row['quote'] is! String) {
      continue;
    }
    final label = (row['label'] as String).trim(),
        value = (row['value'] as String).trim(),
        quote = row['quote'] as String,
        card = row['card_id'] as String;
    if (label.isEmpty ||
        label.characters.length > 6 ||
        quote.isEmpty ||
        !evidence.any(
          (e) => e['card_id'] == card && (e['text'] as String).contains(quote),
        )) {
      continue;
    }
    if (!values.add(jsonEncode([label, value]))) continue;
    result.add((label: label, value: value, cardId: card, quote: quote));
    if (result.length == 5) break;
  }
  return result;
}

Future<int> publishPersonInfoSuggestions(
  Store s,
  PersonInfoContext context,
  List<Map> proposed,
) => s.tx(() async {
  final current = await readPersonInfoContext(s, context.personId);
  if (current == null || current.hash != context.hash) return 0;
  var count = 0;
  for (final item in validatedPersonInfoSuggestions(context, proposed)) {
    // 给模型的是挑出来的小句，拼在一起的两句在原文里未必相连：引文必须是原文里连续的一段
    if ((await s.q('SELECT 1 FROM cards WHERE id=? AND instr(content, ?) > 0', [item.cardId, item.quote])).isEmpty) continue;
    if ((await s.q(
      'SELECT 1 FROM person_fields WHERE person_id=? AND label=? AND value=? AND revoked_utc_ms IS NULL',
      [context.personId, item.label, item.value],
    )).isNotEmpty) {
      continue;
    }
    // 性别、关系（docs/person-views-plan.md §2）：性别只收"男 / 女"，填了就不再建议；关系可以有几个，和已有的说得差不多（一个包着另一个）的不提。
    // 这一项已有待定建议的不再建议
    if (defaultLabels.contains(item.label)) {
      if (item.label == genderLabel && !const {'男', '女'}.contains(item.value)) continue;
      final has = [
        for (final r in await s.q("SELECT value FROM person_fields WHERE person_id=? AND label=? AND value<>'' AND revoked_utc_ms IS NULL", [context.personId, item.label])) r['value'] as String,
      ];
      if (item.label == genderLabel ? has.isNotEmpty : has.any((v) => v.contains(item.value) || item.value.contains(v))) continue;
      if ((await s.q(
        "SELECT 1 FROM person_field_suggestions WHERE person_id=? AND label=? AND state='open' AND revoked_utc_ms IS NULL",
        [context.personId, item.label],
      )).isNotEmpty) {
        continue;
      }
    }
    if ((await s.q(
      'SELECT 1 FROM person_field_suggestions WHERE person_id=? AND label=? AND value=? AND revoked_utc_ms IS NULL',
      [context.personId, item.label, item.value],
    )).isNotEmpty) {
      continue;
    }
    await s.x(
      "INSERT INTO person_field_suggestions(id,person_id,label,value,card_id,quote,state,created_utc_ms) VALUES (?,?,?,?,?,?,'open',?)",
      [
        s.newId(),
        context.personId,
        item.label,
        item.value,
        item.cardId,
        item.quote,
        s.now,
      ],
    );
    count++;
  }
  return count;
});
