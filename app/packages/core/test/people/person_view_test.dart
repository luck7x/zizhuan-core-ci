// "我的看法"（ai-roles A9）：你自己给 TA 的标签和评语。保存、修改、撤销；只给你看，不进发给模型的人物资料。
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
import 'package:zizhuan_core/people/src/pipeline/person_info_context.dart';
import 'package:zizhuan_core/undo/src/undo.dart';

import '../support/people_source.dart';

void main() {
  setUpAll(tzdata.initializeTimeZones);
  late AppDb db;
  late Store s;
  late PeopleCommands people;
  setUp(() async {
    db = assembledDb(NativeDatabase.memory());
    s = assembledStore(db, FakeClock(DateTime.utc(2026, 12, 6, 4).millisecondsSinceEpoch), newId: sequentialIds('v'));
    people = peopleCommands(s);
    await s.x("INSERT INTO people(id,display_name,palette_id,confirmed_utc_ms) VALUES ('p','小张',0,1), ('old','老王',1,1)");
    await s.x("UPDATE people SET archived_utc_ms=1 WHERE id='old'");
  });
  tearDown(() => db.close());

  Future<Map<String, Object?>> view() async {
    final v = await readPersonView(s, 'p');
    return {'tags': [for (final t in v.tags) t.tag], 'note': v.note?.text};
  }

  test('保存、修改、撤销；去掉空白、空的和重复的；没有变化不记命令', () async {
    final first = (await people.setPersonView('p', tags: [' 靠谱 ', '话多', '靠谱', ''], note: ' 做事踏实 '))!;
    expect(await view(), {'tags': ['靠谱', '话多'], 'note': '做事踏实'});
    expect(await people.setPersonView('p', tags: ['靠谱', '话多'], note: '做事踏实'), isNull);
    final second = (await people.setPersonView('p', tags: ['靠谱', '爱运动'], note: ''))!;
    expect(await view(), {'tags': ['靠谱', '爱运动'], 'note': null});
    await UndoCommands(s).undo(second);
    expect(await view(), {'tags': ['靠谱', '话多'], 'note': '做事踏实'});
    await UndoCommands(s).undo(first);
    expect(await view(), {'tags': <String>[], 'note': null});
  });

  test('人物不存在或已归档 → no_person，什么都不写', () async {
    for (final id in ['absent', 'old']) {
      await expectLater(people.setPersonView(id, tags: ['靠谱'], note: '好'),
          throwsA(isA<CommandRejected>().having((e) => e.reason, 'reason', 'no_person')));
    }
    expect(await s.q('SELECT * FROM person_tags UNION ALL SELECT * FROM person_notes'), isEmpty);
  });

  test('只给你看：发给模型的人物资料里没有标签和评语', () async {
    const text = '和小张吃饭。';
    final card = await cardCommands(s).writeCard(text);
    await s.x("INSERT INTO person_aliases(id,person_id,alias,alias_norm,source,created_utc_ms) VALUES ('a','p','小张','小张','user',1)");
    await publishSource(s, card, extraction(text, [person('x', '小张')], [[mention('x', 'participant')]]));
    await people.setPersonView('p', tags: ['靠谱'], note: '做事踏实');
    final input = jsonEncode((await readPersonInfoContext(s, 'p'))!.input);
    expect(input, contains('和小张吃饭'));
    expect(input, isNot(anyOf(contains('靠谱'), contains('做事踏实'))));
  });
}
