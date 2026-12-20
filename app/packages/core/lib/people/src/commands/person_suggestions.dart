part of 'person_profiles.dart';

Future<
  List<({String id, String label, String value, String cardId, String quote})>
>
readFieldSuggestions(Store s, String personId) => s.tx(
  () async => [
    for (final row in await s.q(
      "SELECT f.* FROM person_field_suggestions f JOIN cards c ON c.id=f.card_id WHERE f.person_id=? AND f.state='open' "
      "AND f.revoked_utc_ms IS NULL AND c.deleted_utc_ms IS NULL ORDER BY f.created_utc_ms,f.id",
      [personId],
    ))
      (
        id: row['id'] as String,
        label: row['label'] as String,
        value: row['value'] as String,
        cardId: row['card_id'] as String,
        quote: row['quote'] as String,
      ),
  ],
);

Future<List<({String id, String name, List<String> personIds})>>
readGroupSuggestions(Store s) => s.tx(
  () async => [
    for (final row in await s.q(
      "SELECT * FROM group_suggestions WHERE state='open' AND revoked_utc_ms IS NULL ORDER BY created_utc_ms,id LIMIT 3",
    ))
      (
        id: row['id'] as String,
        name: row['name'] as String,
        personIds: (jsonDecode(row['member_ids_json'] as String) as List)
            .cast<String>(),
      ),
  ],
);

mixin PersonSuggestionCommands on PersonProfileCommands {
  Future<Row> _suggestion(String table, String id) async {
    final rows = await s.q(
      "SELECT * FROM $table WHERE id=? AND state='open' AND revoked_utc_ms IS NULL",
      [id],
    );
    if (rows.isEmpty) throw CommandRejected('stale');
    return rows.single;
  }

  Future<String> _decision(
    String kind,
    String table,
    Row row,
    String state,
  ) async {
    final command = await CommandJournal(
      s,
    ).record(kind, args: {'suggestionTable': table, 'suggestionId': row['id']});
    await s.x(
      'UPDATE $table SET state=?,decided_utc_ms=?,revoked_by_command_id=? WHERE id=?',
      [state, s.now, command, row['id']],
    );
    return command;
  }

  Future<String> acceptFieldSuggestion(String id) => s.tx(() async {
    final row = await _suggestion('person_field_suggestions', id),
        person = row['person_id'] as String;
    await _profilePerson(person);
    if ((await s.q(
      'SELECT 1 FROM cards WHERE id=? AND deleted_utc_ms IS NULL',
      [row['card_id']],
    )).isEmpty) {
      throw CommandRejected('stale');
    }
    final command = await _decision(
      'acceptFieldSuggestion',
      'person_field_suggestions',
      row,
      'accepted',
    );
    // 性别、关系只有一个值：加上新的就换掉旧的（同一个命令，撤销时一起还原）
    if (singleValueLabels.contains(row['label'])) {
      for (final old in await s.q(
        'SELECT id FROM person_fields WHERE person_id=? AND label=? AND value<>? AND revoked_utc_ms IS NULL',
        [person, row['label'], row['value']],
      )) {
        await CommandJournal(s).revoke('person_fields', old['id'] as String, command);
      }
    }
    if ((await s.q(
      'SELECT 1 FROM person_fields WHERE person_id=? AND label=? AND value=? AND revoked_utc_ms IS NULL',
      [person, row['label'], row['value']],
    )).isEmpty) {
      await CommandJournal(s).insertOwned('person_fields', command, {
        'id': s.newId(),
        'person_id': person,
        'label': row['label'],
        'value': row['value'],
        'position': await _nextPosition('person_fields', person: person),
        'created_utc_ms': s.now,
      });
    }
    return command;
  });
  Future<String> dismissFieldSuggestion(String id) => s.tx(() async {
    final row = await _suggestion('person_field_suggestions', id);
    return _decision(
      'dismissFieldSuggestion',
      'person_field_suggestions',
      row,
      'dismissed',
    );
  });
  Future<String> acceptGroupSuggestion(
    String id, {
    required String name,
    List<String>? personIds,
  }) => s.tx(() async {
    final row = await _suggestion('group_suggestions', id),
        members = (jsonDecode(row['member_ids_json'] as String) as List)
            .cast<String>();
    final selected = personIds ?? members;
    if (selected.any((p) => !members.contains(p))) {
      throw CommandRejected('stale');
    }
    final command = await _decision(
      'acceptGroupSuggestion',
      'group_suggestions',
      row,
      'accepted',
    );
    await _createGroupOwned(name, personIds: selected, commandId: command);
    return command;
  });
  Future<String> dismissGroupSuggestion(String id) => s.tx(() async {
    final row = await _suggestion('group_suggestions', id);
    return _decision(
      'dismissGroupSuggestion',
      'group_suggestions',
      row,
      'dismissed',
    );
  });
}
