// "我的看法"（ai-roles A9；2026-12-19 起是标签 + 一串带录入时间的看法，docs/person-views-plan.md §1）：保存、修改、撤销；
// 只给你看，不进人物资料建议的输入，也不进认人用的人物档案。
import 'dart:convert';

import 'package:drift/native.dart';
import 'package:test/test.dart';
import 'package:timezone/data/latest.dart' as tzdata;
import 'package:zizhuan_core/assembly/assembly.dart';
import 'package:zizhuan_core/base/src/clock.dart';
import 'package:zizhuan_core/base/src/ids.dart';
import 'package:zizhuan_core/infra/src/commands/command_log.dart';
import 'package:zizhuan_core/infra/src/db/database.dart';
import 'package:zizhuan_core/infra/src/db/store.dart';
import 'package:zizhuan_core/people/src/commands/people.dart';
import 'package:zizhuan_core/people/src/knowledge/archive.dart';
import 'package:zizhuan_core/people/src/pipeline/person_info_context.dart';
import 'package:zizhuan_core/undo/src/undo.dart';

import '../support/people_source.dart';

void main() {
  setUpAll(tzdata.initializeTimeZones);
  late AppDb db;
  late Store s;
  late PeopleCommands people;
  late FakeClock clock;
  const tz = 'Asia/Shanghai';
  setUp(() async {
    db = assembledDb(NativeDatabase.memory());
    clock = FakeClock(DateTime.utc(2026, 12, 6, 4).millisecondsSinceEpoch);
    s = assembledStore(db, clock, newId: sequentialIds('v'));
    people = peopleCommands(s);
    await s.x("INSERT INTO people(id,display_name,palette_id,confirmed_utc_ms) VALUES ('p','小张',0,1), ('old','老王',1,1)");
    await s.x("UPDATE people SET archived_utc_ms=1 WHERE id='old'");
  });
  tearDown(() => db.close());

  Future<List<String>> tags() async => [for (final t in (await readPersonView(s, 'p')).tags) t.tag];
  Future<List<(String, int)>> thoughts() async => [for (final t in (await readPersonView(s, 'p')).thoughts) (t.text, t.inputUtcMs)];

  test('标签：保存、修改、撤销；去掉空白、空的和重复的；没有变化不记命令', () async {
    final first = (await people.setPersonTags('p', [' 靠谱 ', '话多', '靠谱', '']))!;
    expect(await tags(), ['靠谱', '话多']);
    expect(await people.setPersonTags('p', ['靠谱', '话多']), isNull);
    final second = (await people.setPersonTags('p', ['靠谱', '爱运动']))!;
    expect(await tags(), ['靠谱', '爱运动']);
    await UndoCommands(s).undo(second);
    expect(await tags(), ['靠谱', '话多']);
    await UndoCommands(s).undo(first);
    expect(await tags(), isEmpty);
  });

  test('看法：一条条写，新的在前；改一条录入时间不变、历史留着；删一条；都能撤销', () async {
    final t0 = clock.nowUtcMs();
    final a = await people.addPersonThought('p', ' 做事踏实 ', inputUtcMs: t0 - 86400000, tz: tz);
    final b = await people.addPersonThought('p', '最近有点疏远', inputUtcMs: t0, tz: tz);
    expect(await thoughts(), [('最近有点疏远', t0), ('做事踏实', t0 - 86400000)]);
    final id = (await readPersonView(s, 'p')).thoughts.last.id;
    expect(await people.editPersonThought(id, '做事踏实', inputUtcMs: t0 - 86400000, tz: tz), isNull); // 没变
    final edit = (await people.editPersonThought(id, '做事踏实，靠得住', inputUtcMs: t0 - 86400000, tz: tz))!;
    expect(await thoughts(), [('最近有点疏远', t0), ('做事踏实，靠得住', t0 - 86400000)]);
    expect(await s.q('SELECT text FROM person_notes WHERE revoked_utc_ms IS NOT NULL'), [{'text': '做事踏实'}]);
    final removed = await people.removePersonThought((await readPersonView(s, 'p')).thoughts.first.id);
    expect(await thoughts(), [('做事踏实，靠得住', t0 - 86400000)]);
    await UndoCommands(s).undo(removed);
    await UndoCommands(s).undo(edit);
    expect(await thoughts(), [('最近有点疏远', t0), ('做事踏实', t0 - 86400000)]);
    await UndoCommands(s).undo(b);
    await UndoCommands(s).undo(a);
    expect(await thoughts(), isEmpty);
  });

  test('看法：空的、未来的时间不收；v24 以前的那条评语按保存时间算录入时间', () async {
    await expectLater(people.addPersonThought('p', '  ', inputUtcMs: clock.nowUtcMs(), tz: tz),
        throwsA(isA<CommandRejected>().having((e) => e.reason, 'reason', 'empty')));
    await expectLater(people.addPersonThought('p', '好', inputUtcMs: clock.nowUtcMs() + 60000, tz: tz),
        throwsA(isA<CommandRejected>().having((e) => e.reason, 'reason', 'future')));
    await s.x("INSERT INTO person_notes(id,person_id,text,created_utc_ms) VALUES ('legacy','p','老评语',5)");
    expect((await readPersonView(s, 'p')).thoughts.single, (id: 'legacy', text: '老评语', inputUtcMs: 5, tz: null));
  });

  test('人物不存在或已归档 → no_person，什么都不写', () async {
    for (final id in ['absent', 'old']) {
      await expectLater(people.setPersonTags(id, ['靠谱']), throwsA(isA<CommandRejected>().having((e) => e.reason, 'reason', 'no_person')));
      await expectLater(people.addPersonThought(id, '好', inputUtcMs: 1, tz: tz),
          throwsA(isA<CommandRejected>().having((e) => e.reason, 'reason', 'no_person')));
    }
    expect(await s.q('SELECT * FROM person_tags UNION ALL SELECT id, person_id, text, created_utc_ms, origin_command_id, revoked_by_command_id, revoked_utc_ms FROM person_notes'),
        isEmpty);
  });

  test('只给你看：人物资料建议的输入里没有标签和看法；认人用的人物档案里有标签、没有看法', () async {
    const text = '和小张吃饭。';
    final card = await cardCommands(s).writeCard(text);
    await s.x("INSERT INTO person_aliases(id,person_id,alias,alias_norm,source,created_utc_ms) VALUES ('a','p','小张','小张','user',1)");
    await publishSource(s, card, extraction(text, [person('x', '小张')], [[mention('x', 'participant')]]));
    await people.setPersonTags('p', ['靠谱']);
    await people.addPersonThought('p', '做事踏实', inputUtcMs: clock.nowUtcMs(), tz: tz);
    final input = jsonEncode((await readPersonInfoContext(s, 'p'))!.input);
    expect(input, contains('和小张吃饭'));
    expect(input, isNot(anyOf(contains('靠谱'), contains('做事踏实'))));
    final archive = (await readArchive(s)).text;
    expect(archive, contains('你的标签：靠谱'));
    expect(archive, isNot(contains('做事踏实')));
  });
}
