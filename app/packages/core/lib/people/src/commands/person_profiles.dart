import 'dart:convert';

import '../domain/identity.dart';
import '../../../infra/src/db/store.dart';
import '../../../infra/src/commands/command_log.dart';

part 'person_suggestions.dart';

Future<List<({String id, String label, String value})>> readPersonFields(
  Store s,
  String personId,
) => s.tx(
  () async => [
    for (final row in await s.q(
      'SELECT id,label,value FROM person_fields WHERE person_id=? AND revoked_utc_ms IS NULL ORDER BY position,created_utc_ms,id',
      [personId],
    ))
      (
        id: row['id'] as String,
        label: row['label'] as String,
        value: row['value'] as String,
      ),
  ],
);

Future<List<({String id, String name, int members})>> readGroups(Store s) =>
    s.tx(
      () async => [
        for (final row in await s.q(
          'SELECT g.id,g.name,(SELECT COUNT(*) FROM person_group_members m JOIN people p ON p.id=m.person_id '
          'WHERE m.group_id=g.id AND m.revoked_utc_ms IS NULL AND p.archived_utc_ms IS NULL AND p.merged_into IS NULL) AS members '
          'FROM person_groups g WHERE g.revoked_utc_ms IS NULL ORDER BY g.position,g.name,g.created_utc_ms,g.id',
        ))
          (
            id: row['id'] as String,
            name: row['name'] as String,
            members: row['members'] as int,
          ),
      ],
    );

Future<Map<String, List<String>>> readGroupMembership(Store s) =>
    s.tx(() async {
      final result = <String, List<String>>{};
      for (final row in await s.q(
        'SELECT m.person_id,m.group_id FROM person_group_members m JOIN person_groups g ON g.id=m.group_id JOIN people p ON p.id=m.person_id '
        'WHERE m.revoked_utc_ms IS NULL AND g.revoked_utc_ms IS NULL AND p.archived_utc_ms IS NULL AND p.merged_into IS NULL '
        'ORDER BY g.position,g.name,m.position,m.created_utc_ms,m.id',
      )) {
        (result[row['person_id'] as String] ??= []).add(
          row['group_id'] as String,
        );
      }
      return result;
    });

/// "我的看法"：有效的标签（按添加先后）和评语（没有就是 null）。
Future<({List<({String id, String tag})> tags, ({String id, String text})? note})> readPersonView(Store s, String personId) async {
  final tags = [
    for (final r in await s.q('SELECT id, tag FROM person_tags WHERE person_id=? AND revoked_utc_ms IS NULL ORDER BY created_utc_ms, id', [personId]))
      (id: r['id'] as String, tag: r['tag'] as String),
  ];
  final note = (await s.q('SELECT id, text FROM person_notes WHERE person_id=? AND revoked_utc_ms IS NULL ORDER BY created_utc_ms DESC, id DESC LIMIT 1',
      [personId])).firstOrNull;
  return (tags: tags, note: note == null ? null : (id: note['id'] as String, text: note['text'] as String));
}

/// 三张人工表沿用 CommandJournal 的新建/作废逆操作，PeopleCommands 直接提供这些方法。
mixin PersonProfileCommands {
  Store get s;

  Future<void> _profilePerson(String id) async {
    if ((await s.q(
      'SELECT 1 FROM people WHERE id=? AND archived_utc_ms IS NULL AND merged_into IS NULL',
      [id],
    )).isEmpty) {
      throw CommandRejected('no_person');
    }
  }

  Future<Row> _profileGroup(String id) async {
    final rows = await s.q(
      'SELECT * FROM person_groups WHERE id=? AND revoked_utc_ms IS NULL',
      [id],
    );
    if (rows.isEmpty) throw CommandRejected('stale');
    return rows.single;
  }

  String _fieldLabel(String label) {
    if (label.trim().isEmpty) throw CommandRejected('empty');
    return label.trim();
  }

  Future<String> _groupName(String name, {String? except}) async {
    final norm = normalizePersonText(name);
    if (norm.isEmpty) throw CommandRejected('empty');
    if ((await s.q(
      'SELECT 1 FROM person_groups WHERE name=? AND revoked_utc_ms IS NULL AND (? IS NULL OR id<>?)',
      [norm, except, except],
    )).isNotEmpty) {
      throw CommandRejected('duplicate');
    }
    return norm;
  }

  Future<int> _nextPosition(String table, {String? person}) async {
    final where = person == null ? '' : ' AND person_id=?';
    return (await s.q(
          'SELECT COALESCE(MAX(position),-1)+1 AS position FROM $table WHERE revoked_utc_ms IS NULL$where',
          [?person],
        )).single['position']
        as int;
  }

  Future<Row> _profileField(String id) async {
    final rows = await s.q(
      'SELECT * FROM person_fields WHERE id=? AND revoked_utc_ms IS NULL',
      [id],
    );
    if (rows.isEmpty) throw CommandRejected('stale');
    await _profilePerson(rows.single['person_id'] as String);
    return rows.single;
  }

  Future<String> addPersonField(
    String personId,
    String label, {
    String value = '',
  }) => s.tx(() async {
    await _profilePerson(personId);
    final text = _fieldLabel(label), journal = CommandJournal(s);
    final command = await journal.record(
      'addPersonField',
      args: {'personId': personId},
    );
    await journal.insertOwned('person_fields', command, {
      'id': s.newId(),
      'person_id': personId,
      'label': text,
      'value': value,
      'position': await _nextPosition('person_fields', person: personId),
      'created_utc_ms': s.now,
    });
    return command;
  });

  Future<String> editPersonField(
    String fieldId, {
    required String label,
    required String value,
  }) => s.tx(() async {
    final old = await _profileField(fieldId),
        text = _fieldLabel(label),
        journal = CommandJournal(s);
    final command = await journal.record(
      'editPersonField',
      args: {'personId': old['person_id'], 'fieldId': fieldId},
    );
    await journal.revoke('person_fields', fieldId, command);
    await journal.insertOwned('person_fields', command, {
      'id': s.newId(),
      'person_id': old['person_id'],
      'label': text,
      'value': value,
      'position': old['position'],
      'created_utc_ms': s.now,
    });
    return command;
  });

  /// 保存"我的看法"：[tags] 去掉首尾空白、空的和重复的；[note] 空 = 没有评语。一次保存一个命令（可撤销），没有变化不记、返回 null。
  Future<String?> setPersonView(String personId, {required List<String> tags, required String note}) => s.tx(() async {
    await _profilePerson(personId);
    final want = {for (final t in tags) if (t.trim().isNotEmpty) t.trim()}.toList(), text = note.trim();
    final old = await readPersonView(s, personId);
    final drop = [for (final t in old.tags) if (!want.contains(t.tag)) t.id];
    final add = [for (final t in want) if (!old.tags.any((x) => x.tag == t)) t];
    final noteChanged = (old.note?.text ?? '') != text;
    if (drop.isEmpty && add.isEmpty && !noteChanged) return null;
    final journal = CommandJournal(s);
    final command = await journal.record('editPersonView', args: {'personId': personId});
    for (final id in drop) {
      await journal.revoke('person_tags', id, command);
    }
    for (final tag in add) {
      await journal.insertOwned('person_tags', command, {'id': s.newId(), 'person_id': personId, 'tag': tag, 'created_utc_ms': s.now});
    }
    if (noteChanged) {
      if (old.note != null) await journal.revoke('person_notes', old.note!.id, command);
      if (text.isNotEmpty) await journal.insertOwned('person_notes', command, {'id': s.newId(), 'person_id': personId, 'text': text, 'created_utc_ms': s.now});
    }
    return command;
  });

  Future<String> removePersonField(String fieldId) => s.tx(() async {
    final old = await _profileField(fieldId), journal = CommandJournal(s);
    final command = await journal.record(
      'removePersonField',
      args: {'personId': old['person_id'], 'fieldId': fieldId},
    );
    await journal.revoke('person_fields', fieldId, command);
    return command;
  });

  Future<String> _insertMembership(
    CommandJournal journal,
    String command,
    String group,
    String person,
    int? position,
  ) async {
    final id = s.newId();
    await journal.insertOwned('person_group_members', command, {
      'id': id,
      'group_id': group,
      'person_id': person,
      'position': position,
      'created_utc_ms': s.now,
    });
    return id;
  }

  Future<String> createGroup(String name,{List<String> personIds=const []}) => _createGroupOwned(name,personIds:personIds);

  Future<String> _createGroupOwned(
    String name, {
    List<String> personIds = const [],
    String? commandId,
  }) => s.tx(() async {
    final text = await _groupName(name), people = personIds.toSet().toList();
    for (final person in people) {
      await _profilePerson(person);
    }
    final journal = CommandJournal(s), group = s.newId();
    final command = commandId ?? await journal.record('createGroup',args: {'groupId': group});
    if(commandId!=null) {
      final args=(jsonDecode((await s.q('SELECT args_json FROM command_log WHERE id=?',[command])).single['args_json'] as String) as Map).cast<String,Object?>();
      await journal.updateArgs(command,{...args,'groupId':group});
    }
    await journal.insertOwned('person_groups', command, {
      'id': group,
      'name': text,
      'position': await _nextPosition('person_groups'),
      'created_utc_ms': s.now,
    });
    for (var i = 0; i < people.length; i++) {
      await _insertMembership(journal, command, group, people[i], i);
    }
    return command;
  });

  Future<String> renameGroup(String groupId, String name) => s.tx(() async {
    final old = await _profileGroup(groupId),
        text = await _groupName(name, except: groupId),
        journal = CommandJournal(s);
    final command = await journal.record(
      'renameGroup',
      args: {'groupId': groupId},
    );
    if (old['name'] == text) return command;
    final members = await s.q(
      'SELECT * FROM person_group_members WHERE group_id=? AND revoked_utc_ms IS NULL ORDER BY position,created_utc_ms,id',
      [groupId],
    );
    await journal.revoke('person_groups', groupId, command);
    final next = s.newId();
    await journal.insertOwned('person_groups', command, {
      'id': next,
      'name': text,
      'position': old['position'],
      'created_utc_ms': s.now,
    });
    for (final member in members) {
      await journal.revoke(
        'person_group_members',
        member['id'] as String,
        command,
      );
      await _insertMembership(
        journal,
        command,
        next,
        member['person_id'] as String,
        member['position'] as int?,
      );
    }
    return command;
  });

  Future<String> deleteGroup(String groupId) => s.tx(() async {
    await _profileGroup(groupId);
    final journal = CommandJournal(s),
        command = await CommandJournal(s)
            .record('deleteGroup', args: {'groupId': groupId});
    for (final row in await s.q(
      'SELECT id FROM person_group_members WHERE group_id=? AND revoked_utc_ms IS NULL',
      [groupId],
    )) {
      await journal.revoke(
        'person_group_members',
        row['id'] as String,
        command,
      );
    }
    await journal.revoke('person_groups', groupId, command);
    return command;
  });

  Future<String> setPersonGroups(String personId, List<String> groupIds) =>
      s.tx(() async {
        await _profilePerson(personId);
        final groups = groupIds.toSet().toList();
        for (final group in groups) {
          await _profileGroup(group);
        }
        final old = await s.q(
          'SELECT * FROM person_group_members WHERE person_id=? AND revoked_utc_ms IS NULL',
          [personId],
        );
        final journal = CommandJournal(s),
            command = await CommandJournal(s)
                .record('setPersonGroups', args: {'personId': personId});
        for (final member in old.where(
          (m) => !groups.contains(m['group_id']),
        )) {
          await journal.revoke(
            'person_group_members',
            member['id'] as String,
            command,
          );
        }
        for (var i = 0; i < groups.length; i++) {
          if (!old.any((m) => m['group_id'] == groups[i])) {
            await _insertMembership(journal, command, groups[i], personId, i);
          }
        }
        return command;
      });

  Future<String> setGroupMembers(String groupId, List<String> personIds) =>
      s.tx(() async {
        await _profileGroup(groupId);
        final people = personIds.toSet().toList();
        for (final person in people) {
          await _profilePerson(person);
        }
        final old = await s.q(
          'SELECT * FROM person_group_members WHERE group_id=? AND revoked_utc_ms IS NULL',
          [groupId],
        );
        final journal = CommandJournal(s),
            command = await CommandJournal(s)
                .record('setGroupMembers', args: {'groupId': groupId});
        for (final member in old.where(
          (m) => !people.contains(m['person_id']),
        )) {
          await journal.revoke(
            'person_group_members',
            member['id'] as String,
            command,
          );
        }
        for (var i = 0; i < people.length; i++) {
          if (!old.any((m) => m['person_id'] == people[i])) {
            await _insertMembership(journal, command, groupId, people[i], i);
          }
        }
        return command;
      });
}
