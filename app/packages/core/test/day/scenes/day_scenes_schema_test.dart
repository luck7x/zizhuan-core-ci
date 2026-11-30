// 全天整理 v2 条目表的约束与触发器（docs/day-layer-plan.md §4.1，schema v10）：同日、日子不可改、值与范围兜底。
import 'package:drift/native.dart';
import 'package:test/test.dart';
import 'package:zizhuan_core/assembly/assembly.dart';
import 'package:zizhuan_core/base/src/clock.dart';
import 'package:zizhuan_core/infra/src/db/database.dart';
import 'package:zizhuan_core/infra/src/db/store.dart';

import '../../support/sample.dart';

void main() {
  late AppDb db;
  late Store s;
  Future<void> scene(String id, String date, {String? publish, String state = 'active', int? goneSince}) => s.x(
      "INSERT INTO day_scenes (id,logical_date,kind,ordinal,title,time_json,publish_id,state,gone_since_utc_ms) VALUES (?,?,'timeline',0,'吃饭','{}',?,?,?)",
      [id, date, publish ?? 'pub-$date', state, goneSince]);
  Future<void> override(String id, String date, {String op = 'hide', String? value, String scene = 's1'}) => s.x(
      "INSERT INTO day_scene_overrides (id,logical_date,scene_id,base_scene_revision,anchor_json,operation,value_json,remap_state,created_utc_ms) VALUES (?,?,?,1,'[]',?,?,'ok',1)",
      [id, date, scene, op, value]);
  Matcher rejects(String message) => throwsA(isA<SqliteException>().having((e) => e.message, 'message', contains(message)));

  setUp(() async {
    db = assembledDb(NativeDatabase.memory());
    s = assembledStore(db, FakeClock(1));
    for (final statement in sampleSql.split(';\n').where((x) => x.trim().isNotEmpty)) {
      await db.customStatement(statement);
    }
    for (final d in ['2026-11-14', '2026-11-15']) {
      await s.x("INSERT INTO day_publishes (id,logical_date,format,source_hash,card_revisions_json,published_utc_ms) VALUES (?,?,2,'h','{}',1)", ['pub-$d', d]);
    }
    await scene('s1', '2026-11-14');
  });
  tearDown(() => db.close());

  test('覆盖必须与条目同日（插入与改日子、改指向都拦）', () async {
    await override('o1', '2026-11-14');
    await expectLater(override('o2', '2026-11-15'), rejects('day_scene_override_date'));
    await expectLater(s.x("UPDATE day_scene_overrides SET logical_date='2026-11-15' WHERE id='o1'"), rejects('day_scene_override_date'));
    await scene('s2', '2026-11-15');
    await expectLater(s.x("UPDATE day_scene_overrides SET scene_id='s2' WHERE id='o1'"), rejects('day_scene_override_date'));
  });

  test('条目的日子建后不可改；条目必须与它的发布同日', () async {
    await expectLater(s.x("UPDATE day_scenes SET logical_date='2026-11-15' WHERE id='s1'"), rejects('day_scene_date_fixed'));
    await expectLater(scene('s2', '2026-11-14', publish: 'pub-2026-11-15'), rejects('day_scene_publish_date'));
    await expectLater(s.x("UPDATE day_scenes SET publish_id='pub-2026-11-15' WHERE id='s1'"), rejects('day_scene_publish_date'));
    await s.x("UPDATE day_scenes SET title='吃烤肉', revision=2 WHERE id='s1'");
  });

  test('gone 与 gone_since 成对；hide 不带值、其余操作要带值；来源区间合法', () async {
    await expectLater(scene('g1', '2026-11-14', state: 'gone'), throwsA(isA<SqliteException>()));
    await scene('g2', '2026-11-14', state: 'gone', goneSince: 5);
    await expectLater(override('o1', '2026-11-14', value: '{}'), throwsA(isA<SqliteException>()));
    await expectLater(override('o2', '2026-11-14', op: 'set_title'), throwsA(isA<SqliteException>()));
    await override('o3', '2026-11-14', op: 'set_title', value: '{"title":"吃烤肉"}');
    Future<void> source(int a, int b) => s.x("INSERT INTO day_scene_sources (scene_id,card_id,card_revision,span_start,span_end) VALUES ('s1','c1',1,?,?)", [a, b]);
    await expectLater(source(-1, 3), throwsA(isA<SqliteException>()));
    await expectLater(source(3, 3), throwsA(isA<SqliteException>()));
    await source(0, 3);
  });

  test('人物关联至少一条引用；角色合法；删条目连带删来源与人物，有覆盖的条目删不掉', () async {
    Future<void> person(String refs, String role, [int ordinal = 0]) =>
        s.x("INSERT INTO day_scene_people (scene_id,ordinal,refs_json,role) VALUES ('s1',?,?,?)", [ordinal, refs, role]);
    await expectLater(person('[]', 'with'), throwsA(isA<SqliteException>()));
    await expectLater(person('[{"card":"c1"}]', 'friend'), throwsA(isA<SqliteException>()));
    await person('[{"card":"c1","card_revision":1,"selectors":["alias:小张"],"person_id":"p1","surface":"小张"}]', 'with');
    await s.x("INSERT INTO day_scene_sources (scene_id,card_id,card_revision,span_start,span_end) VALUES ('s1','c1',1,0,3)");
    await override('o1', '2026-11-14');
    await expectLater(s.x("DELETE FROM day_scenes WHERE id='s1'"), throwsA(isA<SqliteException>()), reason: '覆盖指向它（外键）');
    await s.x("DELETE FROM day_scene_overrides WHERE id='o1'");
    await s.x("DELETE FROM day_scenes WHERE id='s1'");
    expect(await s.q('SELECT * FROM day_scene_sources'), isEmpty);
    expect(await s.q('SELECT * FROM day_scene_people'), isEmpty);
  });
}
