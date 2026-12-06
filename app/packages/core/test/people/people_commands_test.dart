import 'dart:convert';

import 'package:drift/native.dart';
import 'package:test/test.dart';
import 'package:zizhuan_core/people/src/commands/people.dart';
import 'package:zizhuan_core/undo/src/undo.dart';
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

  setUp(() async {
    db = assembledDb(NativeDatabase.memory());
    s = assembledStore(db, FakeClock(DateTime.utc(2026, 11, 18).millisecondsSinceEpoch), newId: sequentialIds('person-edit'));
    people = peopleCommands(s);
    await s.x('INSERT INTO people (id, display_name, palette_id, color_light_argb, color_dark_argb, met_on, confirmed_utc_ms) '
        "VALUES ('P', '陈明', 2, 4281558681, 4288260556, '2020-02-29', ?)", [s.now]);
    await s.x("INSERT INTO person_aliases (id, person_id, alias, alias_norm, source, created_utc_ms) VALUES ('alias', 'P', '小陈', '小陈', 'confirm', ?)", [s.now]);
  });
  tearDown(() => db.close());

  Future<Row> person() async => (await s.q("SELECT * FROM people WHERE id='P'")).single;
  Future<String> dump() async {
    final tables = await s.q("SELECT name FROM sqlite_master WHERE type='table' AND name NOT LIKE 'sqlite_%' AND name NOT GLOB 'search_index*' AND name<>'search_dirty' ORDER BY name");
    return jsonEncode({for (final t in tables) t['name'] as String: await s.q('SELECT * FROM "${t['name']}" ORDER BY rowid')});
  }

  test('编辑名字、颜色、认识日期并添加规范化别名；一次撤销恢复全部旧值', () async {
    final old = await person(), oldAlias = (await s.q('SELECT * FROM person_aliases')).single;
    final command = await people.editPerson('P', name: ' 新名字 ', palette: 11, metOn: '2026-11-18',
        addAliases: [' Ａｌｉｃｅ ', 'Alice', '新名字', '小陈']);
    expect(await person(), {...old, 'display_name': '新名字', 'palette_id': 11, 'color_light_argb': null, 'color_dark_argb': null, 'met_on': '2026-11-18'});
    final log = (await s.q('SELECT * FROM command_log')).single;
    expect(log, allOf(containsPair('id', command), containsPair('kind', 'editPerson'), containsPair('card_id', null)));
    expect((await s.q("SELECT * FROM person_aliases WHERE id='alias'")).single, oldAlias);
    final alias = (await s.q('SELECT * FROM person_aliases WHERE origin_command_id=?', [command])).single;
    expect(alias, allOf(containsPair('alias_norm', 'Alice'), containsPair('source', 'user'), containsPair('scope', 'global'),
        containsPair('context_person_id', null), containsPair('revoked_utc_ms', null)));
    final undo = await UndoCommands(s).undo(command);
    expect(await person(), old);
    expect((await s.q('SELECT * FROM person_aliases WHERE id=?', [alias['id']])).single,
        {...alias, 'revoked_by_command_id': undo, 'revoked_utc_ms': s.now});
    expect((await s.q("SELECT * FROM person_aliases WHERE id='alias'")).single, oldAlias);
    expect((await s.q('SELECT undone_by_command_id FROM command_log WHERE id=?', [command])).single['undone_by_command_id'], undo);
  });

  test('删除别名仅作废，可同时清空认识日期；撤销还原别名原行，未传字段不变', () async {
    final old = await person(), alias = (await s.q('SELECT * FROM person_aliases')).single;
    final command = await people.editPerson('P', removeAliasIds: ['alias'], clearMetOn: true);
    expect(await person(), {...old, 'met_on': null});
    expect((await s.q('SELECT * FROM person_aliases')).single,
        {...alias, 'revoked_by_command_id': command, 'revoked_utc_ms': s.now});
    await UndoCommands(s).undo(command);
    expect(await person(), old);
    expect((await s.q('SELECT * FROM person_aliases')).single, alias);
  });

  test('空名字拒绝，人物、别名和命令日志均不变', () async {
    final before = await dump();
    await expectLater(people.editPerson('P', name: ' \t\n ', palette: 4, addAliases: ['别名']),
        throwsA(isA<CommandRejected>().having((e) => e.reason, 'reason', 'empty')));
    expect(await dump(), before);
  });

  test('设置同门标签建立并复用唯一的我，无向关系两端为我和对方，重复设置不改关系行', () async {
    final command = await people.editPerson('P', relationToMe: (kind: 'classmate', personIsA: true, label: ' 同门 '));
    final self = (await s.q('SELECT * FROM people WHERE is_self=1')).single;
    expect(self, allOf(containsPair('display_name', '我'), containsPair('palette_id', 0), containsPair('confirmed_utc_ms', s.now)));
    final relation = (await s.q("SELECT * FROM user_relations WHERE state='active'")).single;
    expect({relation['a_person_id'], relation['b_person_id']}, {self['id'], 'P'});
    expect((relation['a_person_id'] as String).compareTo(relation['b_person_id'] as String), lessThan(0));
    expect(relation, allOf(containsPair('kind', 'classmate'), containsPair('directed', 0),
        containsPair('period', 'current'), containsPair('label', '同门')));
    expect((await s.q('SELECT * FROM user_relations')).single['origin_command_id'], command);
    final before = await s.q('SELECT * FROM user_relations ORDER BY relation_key');
    await people.editPerson('P', relationToMe: (kind: 'classmate', personIsA: false, label: '同门'));
    expect(await s.q('SELECT * FROM user_relations ORDER BY relation_key'), before, reason: '无向关系不因 personIsA 改变；相同关系不重复写');
    await s.x("INSERT INTO people (id, display_name, palette_id, confirmed_utc_ms) VALUES ('Q', '李明', 1, ?)", [s.now]);
    await people.editPerson('Q', relationToMe: (kind: 'friend', personIsA: false, label: '   '));
    expect(await s.q('SELECT * FROM people WHERE is_self=1'), [self]);
    expect(await s.q("SELECT * FROM user_relations WHERE state='active'"), hasLength(2));
    expect((await s.q("SELECT * FROM user_relations WHERE state='active' AND kind='friend'")).single['label'], isNull);
    expect(await s.q('PRAGMA foreign_key_check'), isEmpty);
  });

  test('同门改导师按对方是 a 定向、仅一条 active，撤销作废新行并恢复原同门行', () async {
    await people.editPerson('P', relationToMe: (kind: 'classmate', personIsA: false, label: '同门'));
    final old = (await s.q('SELECT * FROM user_relations')).single, self = (await s.q('SELECT id FROM people WHERE is_self=1')).single['id'];
    final command = await people.editPerson('P', relationToMe: (kind: 'teacher_student', personIsA: true, label: ' 导师 '));
    expect((await s.q("SELECT * FROM user_relations WHERE state='active'")).single,
        allOf(containsPair('a_person_id', 'P'), containsPair('b_person_id', self), containsPair('directed', 1),
          containsPair('kind', 'teacher_student'), containsPair('label', '导师'), containsPair('origin_command_id', command)));
    expect((await s.q('SELECT * FROM user_relations WHERE relation_key=?', [old['relation_key']])).single,
        {...old, 'state': 'revoked', 'revoked_by_command_id': command});
    final undo = await UndoCommands(s).undo(command);
    expect((await s.q("SELECT * FROM user_relations WHERE state='active'")).single, old);
    expect((await s.q("SELECT * FROM user_relations WHERE state='active'")).single, allOf(containsPair('relation_key', old['relation_key']), containsPair('label', '同门')));
    expect((await s.q('SELECT * FROM user_relations WHERE origin_command_id=?', [command])).single,
        allOf(containsPair('state', 'revoked'), containsPair('revoked_by_command_id', undo)));
    final otherDirection = await people.editPerson('P', relationToMe: (kind: 'superior_subordinate', personIsA: false, label: '下属'));
    expect((await s.q("SELECT * FROM user_relations WHERE state='active'")).single,
        allOf(containsPair('a_person_id', self), containsPair('b_person_id', 'P'), containsPair('directed', 1)));
    await UndoCommands(s).undo(otherDirection);
    expect((await s.q("SELECT * FROM user_relations WHERE state='active'")).single, old);
  });

  test('清除与我的关系仅作废旧行，撤销恢复；首次清空无关系时不建立我', () async {
    await people.editPerson('P', clearRelationToMe: true);
    expect(await s.q('SELECT * FROM people WHERE is_self=1'), isEmpty);
    await people.editPerson('P', relationToMe: (kind: 'classmate', personIsA: false, label: '同门'));
    final old = (await s.q('SELECT * FROM user_relations')).single, self = (await s.q('SELECT * FROM people WHERE is_self=1')).single;
    final command = await people.editPerson('P', clearRelationToMe: true);
    expect(await s.q("SELECT * FROM user_relations WHERE state='active'"), isEmpty);
    expect((await s.q('SELECT * FROM user_relations')).single, {...old, 'state': 'revoked', 'revoked_by_command_id': command});
    await UndoCommands(s).undo(command);
    expect((await s.q('SELECT * FROM user_relations')).single, old);
    expect((await s.q("SELECT * FROM user_relations WHERE state='active'")).single['label'], '同门');
    expect((await s.q('SELECT * FROM people WHERE is_self=1')).single, self);
  });

  test('关系设置与清空互斥，未知 kind 拒绝；拒绝时人物、关系和日志全库不变', () async {
    final before = await dump();
    await expectLater(people.editPerson('P', name: '新名', relationToMe: (kind: 'friend', personIsA: false, label: '朋友'), clearRelationToMe: true),
        throwsA(isA<CommandRejected>().having((e) => e.reason, 'reason', 'conflict')));
    expect(await dump(), before);
    await expectLater(people.editPerson('P', name: '新名', relationToMe: (kind: 'other', personIsA: true, label: '其它')),
        throwsA(isA<CommandRejected>().having((e) => e.reason, 'reason', 'bad_kind')));
    expect(await dump(), before);
  });
}
