import 'dart:convert';

import '../domain/identity.dart';
import '../../../infra/src/db/store.dart';
import '../../../infra/src/commands/command_log.dart';

part 'person_suggestions.dart';

/// 默认资料里的两项（docs/person-views-plan.md §2）：人物页固定显示；性别只有一个值，关系可以有几个（docs/control-plan.md §1）；AI 的资料建议也用这两个标签。认识时间是 people.met_on。
const genderLabel = '性别', relationLabel = '关系';
const defaultLabels = {genderLabel, relationLabel};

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

Future<List<({String id, String name, String bond, int members})>> readGroups(Store s) =>
    s.tx(
      () async => [
        for (final row in await s.q(
          'SELECT g.id,g.name,g.bond,(SELECT COUNT(*) FROM person_group_members m JOIN people p ON p.id=m.person_id '
          'WHERE m.group_id=g.id AND m.revoked_utc_ms IS NULL AND p.archived_utc_ms IS NULL AND p.merged_into IS NULL) AS members '
          'FROM person_groups g WHERE g.revoked_utc_ms IS NULL ORDER BY g.position,g.name,g.created_utc_ms,g.id',
        ))
          (
            id: row['id'] as String,
            name: row['name'] as String,
            bond: row['bond'] as String,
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

/// 一条看法（docs/person-views-plan.md §1）：[inputUtcMs] 是录入时间（v24 以前的那条评语没有，按保存时间算）；[tz] 为空时按调用方的默认时区显示。
typedef PersonThought = ({String id, String text, int inputUtcMs, String? tz});

/// "我的看法"：有效的标签（按添加先后）和看法（新的在前）。
Future<({List<({String id, String tag})> tags, List<PersonThought> thoughts})> readPersonView(Store s, String personId) async {
  final tags = [
    for (final r in await s.q('SELECT id, tag FROM person_tags WHERE person_id=? AND revoked_utc_ms IS NULL ORDER BY created_utc_ms, id', [personId]))
      (id: r['id'] as String, tag: r['tag'] as String),
  ];
  return (tags: tags, thoughts: await readPersonThoughts(s, personId));
}

/// 看法，新的在前；[oldestFirst] 时按时间顺序（给模型）。
Future<List<PersonThought>> readPersonThoughts(Store s, String personId, {bool oldestFirst = false}) async {
  final order = oldestFirst ? 'ASC' : 'DESC';
  return [
    for (final r in await s.q('SELECT id, text, COALESCE(input_utc_ms, created_utc_ms) AS at, input_tz FROM person_notes '
        'WHERE person_id=? AND revoked_utc_ms IS NULL ORDER BY at $order, created_utc_ms $order, id $order', [personId]))
      (id: r['id'] as String, text: r['text'] as String, inputUtcMs: r['at'] as int, tz: r['input_tz'] as String?),
  ];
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

  /// 保存看法标签：去掉首尾空白、空的和重复的。一次保存一个命令（可撤销），没有变化不记、返回 null。
  Future<String?> setPersonTags(String personId, List<String> tags) => s.tx(() async {
    await _profilePerson(personId);
    final want = {for (final t in tags) if (t.trim().isNotEmpty) t.trim()}.toList();
    final old = (await readPersonView(s, personId)).tags;
    final drop = [for (final t in old) if (!want.contains(t.tag)) t.id];
    final add = [for (final t in want) if (!old.any((x) => x.tag == t)) t];
    if (drop.isEmpty && add.isEmpty) return null;
    final journal = CommandJournal(s);
    final command = await journal.record('editPersonView', args: {'personId': personId});
    for (final id in drop) {
      await journal.revoke('person_tags', id, command);
    }
    for (final tag in add) {
      await journal.insertOwned('person_tags', command, {'id': s.newId(), 'person_id': personId, 'tag': tag, 'created_utc_ms': s.now});
    }
    return command;
  });

  /// 在原有的上面加一个值（和 AI 聊出来的关系、点了"加上"的建议）；性别是换掉。已经有了返回 null。
  Future<String?> addFieldValue(String personId, String label, String value) async => setFieldValues(personId, label, [
        if (label != genderLabel)
          for (final r in await s.q('SELECT value FROM person_fields WHERE person_id=? AND label=? AND revoked_utc_ms IS NULL ORDER BY position, created_utc_ms, id', [personId, label])) r['value'] as String,
        value,
      ]);

  /// 一个标签现在就是这几个值（docs/control-plan.md §1："对象、同门"；自己添加的资料也一样）：少了的作废、多了的加上，一个命令，能撤销。空的 = 去掉这一条。没有变化返回 null。
  /// [rename]：连标签一起改名。
  Future<String?> setFieldValues(String personId, String label, List<String> values, {String? rename}) => s.tx(() async {
    await _profilePerson(personId);
    final name = _fieldLabel(label), to = rename == null ? name : _fieldLabel(rename), want = [for (final v in {for (final v in values) v.trim()}) if (v.isNotEmpty) v];
    if (want.isEmpty && values.isNotEmpty && !defaultLabels.contains(to)) want.add(''); // 只有标签、没有内容（"爱打球"）
    if (to == genderLabel && (want.length > 1 || want.any((v) => !const {'男', '女'}.contains(v)))) throw CommandRejected('bad_value');
    final old = await s.q('SELECT id, value, position FROM person_fields WHERE person_id=? AND label=? AND revoked_utc_ms IS NULL ORDER BY position, created_utc_ms, id', [personId, name]);
    if (to == name && old.map((r) => r['value']).join('\n') == want.join('\n') && old.length == want.length) return null;
    final journal = CommandJournal(s), command = await journal.record('setPersonField', args: {'personId': personId, 'label': to});
    for (final r in old) {
      await journal.revoke('person_fields', r['id'] as String, command);
    }
    final at = old.isEmpty ? await _nextPosition('person_fields', person: personId) : old.first['position'] ?? 0;
    for (final (i, v) in want.indexed) {
      await journal.insertOwned('person_fields', command,
          {'id': s.newId(), 'person_id': personId, 'label': to, 'value': v, 'position': at, 'created_utc_ms': s.now + i}); // 同一个位置，按先后排
    }
    return command;
  });

  String _thoughtText(String text, int inputUtcMs) {
    final t = text.trim();
    if (t.isEmpty) throw CommandRejected('empty');
    if (inputUtcMs > s.now) throw CommandRejected('future');
    return t;
  }

  /// 写一条看法（docs/person-views-plan.md §1）：录入时间默认是现在，可以改成过去的时间。
  Future<String> addPersonThought(String personId, String text, {required int inputUtcMs, required String tz}) => s.tx(() async {
    await _profilePerson(personId);
    final t = _thoughtText(text, inputUtcMs), journal = CommandJournal(s);
    final command = await journal.record('addPersonThought', args: {'personId': personId});
    await journal.insertOwned('person_notes', command,
        {'id': s.newId(), 'person_id': personId, 'text': t, 'created_utc_ms': s.now, 'input_utc_ms': inputUtcMs, 'input_tz': tz});
    return command;
  });

  Future<Row> _thought(String id) async {
    final rows = await s.q('SELECT * FROM person_notes WHERE id=? AND revoked_utc_ms IS NULL', [id]);
    if (rows.isEmpty) throw CommandRejected('stale');
    await _profilePerson(rows.single['person_id'] as String);
    return rows.single;
  }

  /// 改一条看法：作废旧行、新建一行（历史留着）。没有变化返回 null。
  Future<String?> editPersonThought(String id, String text, {required int inputUtcMs, required String tz}) => s.tx(() async {
    final old = await _thought(id), t = _thoughtText(text, inputUtcMs);
    final oldAt = (old['input_utc_ms'] ?? old['created_utc_ms']) as int;
    if (t == old['text'] && inputUtcMs == oldAt) return null;
    final journal = CommandJournal(s);
    final command = await journal.record('editPersonThought', args: {'personId': old['person_id'], 'noteId': id});
    await journal.revoke('person_notes', id, command);
    await journal.insertOwned('person_notes', command, {'id': s.newId(), 'person_id': old['person_id'], 'text': t, 'created_utc_ms': s.now,
      'input_utc_ms': inputUtcMs, 'input_tz': inputUtcMs == oldAt ? old['input_tz'] ?? tz : tz});
    return command;
  });

  Future<String> removePersonThought(String id) => s.tx(() async {
    final old = await _thought(id), journal = CommandJournal(s);
    final command = await journal.record('removePersonThought', args: {'personId': old['person_id'], 'noteId': id});
    await journal.revoke('person_notes', id, command);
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

  /// [bond]：成员之间互相叫什么（室友、同事），空 = 不推（docs/autobiography-plan.md §7.2 N3）。
  Future<String> createGroup(String name, {List<String> personIds = const [], String bond = ''}) => _createGroupOwned(name, personIds: personIds, bond: bond);

  Future<String> _createGroupOwned(
    String name, {
    List<String> personIds = const [],
    String bond = '',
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
      'bond': bond.trim(),
      'position': await _nextPosition('person_groups'),
      'created_utc_ms': s.now,
    });
    for (var i = 0; i < people.length; i++) {
      await _insertMembership(journal, command, group, people[i], i);
    }
    return command;
  });

  Future<String> renameGroup(String groupId, String name) => editGroup(groupId, name: name);

  /// 改名字、改成员互相叫什么（不传的照旧）。旧行作废、新建一行，成员一起搬过去。
  Future<String> editGroup(String groupId, {String? name, String? bond}) => s.tx(() async {
    final old = await _profileGroup(groupId),
        text = name == null ? old['name'] as String : await _groupName(name, except: groupId),
        called = bond?.trim() ?? old['bond'] as String,
        journal = CommandJournal(s);
    final command = await journal.record(
      'renameGroup',
      args: {'groupId': groupId},
    );
    if (old['name'] == text && old['bond'] == called) return command;
    final members = await s.q(
      'SELECT * FROM person_group_members WHERE group_id=? AND revoked_utc_ms IS NULL ORDER BY position,created_utc_ms,id',
      [groupId],
    );
    await journal.revoke('person_groups', groupId, command);
    final next = s.newId();
    await journal.insertOwned('person_groups', command, {
      'id': next,
      'name': text,
      'bond': called,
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
