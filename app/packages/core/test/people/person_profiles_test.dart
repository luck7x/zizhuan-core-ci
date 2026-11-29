import 'dart:convert';

import 'package:drift/native.dart';
import 'package:test/test.dart';
import 'package:zizhuan_core/people/src/commands/people.dart';
import 'package:zizhuan_core/legacy/extraction/src/corrections/undo.dart';
import 'package:zizhuan_core/base/src/clock.dart';
import 'package:zizhuan_core/base/src/ids.dart';
import 'package:zizhuan_core/infra/src/db/database.dart';
import 'package:zizhuan_core/infra/src/db/store.dart';
import 'package:zizhuan_core/infra/src/commands/command_log.dart';
import 'package:zizhuan_core/assembly/assembly.dart';

void main() {
  late AppDb db;
  late Store s;
  late PeopleCommands people;
  late UndoCommands undo;
  setUp(() async {
    db = assembledDb(NativeDatabase.memory());
    s = assembledStore(
      db,
      FakeClock(DateTime.utc(2026, 11, 19).millisecondsSinceEpoch),
      newId: sequentialIds('profile'),
    );
    people = PeopleCommands(s);
    undo = UndoCommands(s);
    for (final id in ['P', 'Q', 'R']) {
      await s.x(
        'INSERT INTO people(id,display_name,palette_id,confirmed_utc_ms) VALUES (?,?,0,?)',
        [id, id, s.now],
      );
    }
  });
  tearDown(() => db.close());
  Future<String> groupId(String name) async =>
      (await readGroups(s)).singleWhere((g) => g.name == name).id;

  test('自由字段允许同名多值和空值标签，加改删各自一次撤销，位置与原行恢复', () async {
    final added = await people.addPersonField('P', ' 爱好 ', value: '打球');
    final first = (await readPersonFields(s, 'P')).single;
    await people.addPersonField('P', '爱好', value: '画画');
    await people.addPersonField('P', '爱打球');
    final before = await readPersonFields(s, 'P');
    expect(before.map((f) => (f.label, f.value)), [
      ('爱好', '打球'),
      ('爱好', '画画'),
      ('爱打球', ''),
    ]);
    final edited = await people.editPersonField(
      first.id,
      label: '兴趣',
      value: '篮球',
    );
    final changed = await readPersonFields(s, 'P');
    expect(changed.first.label, '兴趣');
    expect(changed.first.value, '篮球');
    expect(changed.first.id, isNot(first.id));
    final removed = await people.removePersonField(changed.first.id);
    expect(await readPersonFields(s, 'P'), changed.skip(1).toList());
    await undo.undo(removed);
    expect(await readPersonFields(s, 'P'), changed);
    await undo.undo(edited);
    expect(await readPersonFields(s, 'P'), before);
    await undo.undo(added);
    expect(await readPersonFields(s, 'P'), before.skip(1).toList());
    expect(
      (await s.q('SELECT revoked_utc_ms FROM person_fields WHERE id=?', [
        first.id,
      ])).single['revoked_utc_ms'],
      s.now,
    );
    expect(
      (await s.q('SELECT kind FROM command_log WHERE id=?', [
        added,
      ])).single['kind'],
      'addPersonField',
    );
  });

  test('建组带成员，改名通过新行承接成员，删除与撤销完整恢复组和成员原行', () async {
    final created = await people.createGroup('同门', personIds: ['P', 'Q']);
    final original = (await readGroups(s)).single,
        originalMembers = await s.q(
          'SELECT * FROM person_group_members ORDER BY id',
        );
    expect(original.members, 2);
    final renamed = await people.renameGroup(original.id, '研究伙伴');
    final current = (await readGroups(s)).single;
    expect(current.name, '研究伙伴');
    expect(current.id, isNot(original.id));
    expect(current.members, 2);
    expect(await readGroupMembership(s), {
      'P': [current.id],
      'Q': [current.id],
    });
    final rows = await s.q(
      'SELECT * FROM person_group_members WHERE group_id=? ORDER BY id',
      [current.id],
    );
    final deleted = await people.deleteGroup(current.id);
    expect(await readGroups(s), isEmpty);
    expect(await readGroupMembership(s), isEmpty);
    await undo.undo(deleted);
    expect(await readGroups(s), [current]);
    expect(
      await s.q(
        'SELECT * FROM person_group_members WHERE group_id=? ORDER BY id',
        [current.id],
      ),
      rows,
    );
    await undo.undo(renamed);
    expect(await readGroups(s), [original]);
    expect(
      await s.q(
        'SELECT * FROM person_group_members WHERE group_id=? ORDER BY id',
        [original.id],
      ),
      originalMembers,
    );
    await undo.undo(created);
    expect(await readGroups(s), isEmpty);
    expect(await readGroupMembership(s), isEmpty);
  });

  test('一人可同时在多组，setPersonGroups只增减集合，一次撤销回到原成员行', () async {
    for (final name in ['A', 'B', 'C']) {
      await people.createGroup(name);
    }
    final a = await groupId('A'),
        b = await groupId('B'),
        c = await groupId('C');
    await people.setPersonGroups('P', [a, b]);
    final before = await s.q(
      "SELECT * FROM person_group_members WHERE person_id='P' AND revoked_utc_ms IS NULL ORDER BY id",
    );
    final command = await people.setPersonGroups('P', [b, c, c]);
    expect(await readGroupMembership(s), {
      'P': [b, c],
    });
    expect((await readGroups(s)).map((g) => g.members), [0, 1, 1]);
    await undo.undo(command);
    expect(await readGroupMembership(s), {
      'P': [a, b],
    });
    expect(
      await s.q(
        "SELECT * FROM person_group_members WHERE person_id='P' AND revoked_utc_ms IS NULL ORDER BY id",
      ),
      before,
    );
  });

  test('按组设置成员原子增减并去重，一次撤销恢复', () async {
    await people.createGroup('朋友', personIds: ['P']);
    final group = await groupId('朋友');
    final before = await s.q(
      'SELECT * FROM person_group_members WHERE revoked_utc_ms IS NULL',
    );
    final command = await people.setGroupMembers(group, ['Q', 'R', 'Q']);
    expect(await readGroupMembership(s), {
      'Q': [group],
      'R': [group],
    });
    expect((await readGroups(s)).single.members, 2);
    await undo.undo(command);
    expect(await readGroupMembership(s), {
      'P': [group],
    });
    expect(
      await s.q(
        'SELECT * FROM person_group_members WHERE revoked_utc_ms IS NULL',
      ),
      before,
    );
  });

  test('归档人物保留字段及成员历史，活动组计数和归属读取排除归档及合并人物', () async {
    await people.addPersonField('P', '爱打球');
    await people.createGroup('运动', personIds: ['P', 'Q']);
    final group = await groupId('运动'),
        fields = await readPersonFields(s, 'P'),
        members = await s.q('SELECT * FROM person_group_members');
    await s.x("UPDATE people SET archived_utc_ms=? WHERE id='P'", [s.now]);
    await s.x("UPDATE people SET merged_into='R' WHERE id='Q'");
    expect(await readGroupMembership(s), isEmpty);
    expect((await readGroups(s)).single.members, 0);
    expect(await readPersonFields(s, 'P'), fields);
    expect(await s.q('SELECT * FROM person_group_members'), members);
    await s.x("UPDATE people SET archived_utc_ms=NULL WHERE id='P'");
    expect(await readGroupMembership(s), {
      'P': [group],
    });
  });

  test('规范化活动组名唯一，空标签/组名和无效对象拒绝且全库不变', () async {
    await people.createGroup(' Ａ组 ');
    await people.createGroup('B组');
    final b = await groupId('B组');
    Future<String> dump() async => jsonEncode([
      await s.q('SELECT * FROM person_fields'),
      await s.q('SELECT * FROM person_groups'),
      await s.q('SELECT * FROM person_group_members'),
      await s.q('SELECT * FROM command_log'),
    ]);
    final before = await dump();
    for (final action in [
      () => people.createGroup('A组'),
      () => people.renameGroup(b, 'Ａ组'),
    ]) {
      await expectLater(
        action(),
        throwsA(
          isA<CommandRejected>().having((e) => e.reason, 'reason', 'duplicate'),
        ),
      );
    }
    await expectLater(
      people.addPersonField('P', ' \n '),
      throwsA(
        isA<CommandRejected>().having((e) => e.reason, 'reason', 'empty'),
      ),
    );
    await expectLater(
      people.createGroup('  '),
      throwsA(
        isA<CommandRejected>().having((e) => e.reason, 'reason', 'empty'),
      ),
    );
    await expectLater(
      people.setGroupMembers(b, ['P', 'missing']),
      throwsA(
        isA<CommandRejected>().having((e) => e.reason, 'reason', 'no_person'),
      ),
    );
    expect(await dump(), before);
  });

  test('新组被后续成员命令使用时撤销遵守依赖；删组后重用组名也须先撤销后来新建', () async {
    final created = await people.createGroup('测试');
    final group = await groupId('测试');
    final members = await people.setGroupMembers(group, ['P']);
    await expectLater(
      undo.undo(created),
      throwsA(
        isA<CommandRejected>().having(
          (e) => e.reason,
          'reason',
          'later_changes',
        ),
      ),
    );
    await undo.undo(members);
    final deleted = await people.deleteGroup(group),
        newGroup = await people.createGroup('测试');
    await expectLater(
      undo.undo(deleted),
      throwsA(
        isA<CommandRejected>().having(
          (e) => e.reason,
          'reason',
          'later_changes',
        ),
      ),
    );
    await undo.undo(newGroup);
    await undo.undo(deleted);
    await undo.undo(created);
    expect(await readGroups(s), isEmpty);
    expect(await s.q('PRAGMA foreign_key_check'), isEmpty);
  });
}
