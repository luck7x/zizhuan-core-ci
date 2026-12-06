// 全天整理 v2 的有效条目（docs/day-layer-plan.md §4.8，D3b）：人工层叠加、人物解析与去重、出处可见与陈旧、人物页先叠加后过滤。
import 'dart:convert';

import 'package:drift/native.dart';
import 'package:test/test.dart';
import 'package:zizhuan_core/assembly/assembly.dart';
import 'package:zizhuan_core/base/src/clock.dart';
import 'package:zizhuan_core/day/src/scenes/scene_read.dart';
import 'package:zizhuan_core/infra/src/db/database.dart';
import 'package:zizhuan_core/infra/src/db/store.dart';

import '../../support/sample.dart';
import '../../support/people_source.dart' show markObserved;

const day = '2026-11-14';

void main() {
  late AppDb db;
  late Store s;
  var n = 0;
  setUp(() async {
    db = assembledDb(NativeDatabase.memory());
    s = assembledStore(db, FakeClock(1));
    for (final statement in sampleSql.split(';\n').where((x) => x.trim().isNotEmpty)) {
      await db.customStatement(statement);
    }
    await s.x("INSERT INTO people(id,display_name,palette_id,confirmed_utc_ms) VALUES ('p2','小王',4,1), ('p3','老李',5,1), ('p4','李老师',6,1)");
    await s.x("UPDATE people SET merged_into='p4' WHERE id='p3'");
    await s.x("INSERT INTO day_publishes (id,logical_date,format,source_hash,card_revisions_json,published_utc_ms) VALUES ('pub',?,2,'h','{}',1)", [day]);
    n = 0;
  });
  tearDown(() => db.close());

  Map<String, Object?> ref(String surface, {String? person, String? pending, String card = 'c1'}) =>
      {'card': card, 'card_revision': 1, 'selectors': ['alias:$surface'], 'person_id': ?person, 'pending': ?pending, 'surface': surface};
  Future<void> cardPerson(String surface, {String? person, String? pending, String card = 'c1'}) async {
    await markObserved(s, card);
    await s.x(
        "INSERT INTO card_people (id,card_id,card_revision,observation_id,segment,person_id,pending_key,role,surface,source,selectors) VALUES (?,?,1,'obs',?,?,?,?,?,?,?)",
        ['m${++n}', card, n, person, pending, 'participant', surface, 'ai', jsonEncode(['alias:$surface'])]);
  }
  Future<void> scene(String id, {String title = '吃饭', String kind = 'timeline', int ordinal = 0, List<(String, int, int)> sources = const [('c1', 0, 7)],
      List<(List<Map<String, Object?>>, String)> people = const []}) async {
    await s.x("INSERT INTO day_scenes (id,logical_date,kind,ordinal,title,time_json,publish_id,state) VALUES (?,?,?,?,?,'{\"slot\":\"晚上\"}','pub','active')",
        [id, day, kind, ordinal, title]);
    for (final (card, a, b) in sources) {
      await s.x('INSERT INTO day_scene_sources (scene_id,card_id,card_revision,span_start,span_end) VALUES (?,?,1,?,?)', [id, card, a, b]);
    }
    for (final (i, (refs, role)) in people.indexed) {
      await s.x('INSERT INTO day_scene_people (scene_id,ordinal,refs_json,role) VALUES (?,?,?,?)', [id, i, jsonEncode(refs), role]);
    }
  }

  Future<void> override(String id, String scene, String op, Object? value, {String state = 'ok', int at = 1}) => s.x(
      'INSERT INTO day_scene_overrides (id,logical_date,scene_id,base_scene_revision,anchor_json,operation,value_json,remap_state,created_utc_ms) VALUES (?,?,?,1,?,?,?,?,?)',
      [id, day, scene, '[]', op, value == null ? null : jsonEncode(value), state, at]);

  test('没有人工修改：AI 标题、时间、出处；人物按卡级结果解析（已确认连到人，待确认只显示称呼）', () async {
    await cardPerson('小王', person: 'p2');
    await cardPerson('小周', pending: 'k-zhou');
    await scene('s1', people: [([ref('小王', pending: 'k-wang')], 'with'), ([ref('小周', pending: 'k-zhou')], 'mentioned')]);
    final x = (await readEffectiveScenes(s, day)).single;
    expect([x.id, x.title, x.titleEdited, x.time, x.cardIds, x.stale, x.editable, x.hidden], ['s1', '吃饭', false, {'slot': '晚上'}, ['c1'], false, true, false]);
    expect(x.people, [(personId: 'p2', text: '小王', role: 'with'), (personId: null, text: '小周', role: 'mentioned')]);
  });

  test('解析后是同一个人：合并成一个，角色同行优先', () async {
    await cardPerson('老李', person: 'p3');
    await cardPerson('李老师', person: 'p4', card: 'c2');
    await scene('s1', sources: [('c1', 0, 7), ('c2', 0, 3)],
        people: [([ref('老李', person: 'p3')], 'mentioned'), ([ref('李老师', person: 'p4', card: 'c2')], 'with')]);
    expect((await readEffectiveScenes(s, day)).single.people, [(personId: 'p4', text: '老李', role: 'with')]);
  });

  test('隐藏、改标题、改人物（人工选的人按合并链；选的称呼按引用解析）；needs_review 的不生效', () async {
    await cardPerson('小周', pending: 'k-zhou');
    await scene('s1', people: [([ref('小周', pending: 'k-zhou')], 'with')]);
    await scene('s2', title: '散步', ordinal: 1);
    await override('o1', 's1', 'set_title', {'title': '和小周吃烤肉'});
    await override('o2', 's1', 'set_people', [{'person_id': 'p3', 'role': 'with'}, {'ref': ref('小周', pending: 'k-zhou'), 'role': 'mentioned'}]);
    await override('o3', 's2', 'hide', null);
    await override('o4', 's1', 'hide', null, state: 'needs_review');
    final shown = await readEffectiveScenes(s, day);
    expect(shown.map((x) => x.id), ['s1'], reason: '隐藏的不显示');
    final x = shown.single;
    expect([x.title, x.titleEdited, x.peopleEdited, x.hidden], ['和小周吃烤肉', true, true, false]);
    expect(x.people, [(personId: 'p4', text: '李老师', role: 'with'), (personId: null, text: '小周', role: 'mentioned')]);
    expect((await readEffectiveScenes(s, day, includeHidden: true)).map((x) => (x.id, x.hidden)), [('s1', false), ('s2', true)]);
  });

  test('出处卡片删掉：只剩删掉的卡就不显示，部分删掉就只列可见的卡；出处改过或来源失效 → 陈旧、不可编辑', () async {
    await scene('s1', sources: [('c1', 0, 7), ('c2', 0, 3)]);
    await scene('s2', title: '跑参数', ordinal: 1, sources: [('c2', 0, 3)]);
    await s.x("UPDATE cards SET deleted_utc_ms=1, purge_after_utc_ms=2 WHERE id='c2'");
    var shown = await readEffectiveScenes(s, day);
    expect(shown.map((x) => '${x.id}:${x.cardIds.join(',')}'), ['s1:c1']);
    expect(shown.single.stale, isFalse);
    await s.x("UPDATE cards SET revision=2 WHERE id='c1'");
    shown = await readEffectiveScenes(s, day);
    expect([shown.single.stale, shown.single.editable], [true, false]);
    await s.x("UPDATE cards SET revision=1 WHERE id='c1'");
    await s.x("UPDATE day_scene_sources SET state='stale' WHERE scene_id='s1' AND card_id='c1'");
    expect((await readEffectiveScenes(s, day)).single.stale, isTrue);
  });

  test('gone 的条目不显示', () async {
    await scene('s1');
    await s.x("UPDATE day_scenes SET state='gone', gone_since_utc_ms=5 WHERE id='s1'");
    expect(await readEffectiveScenes(s, day), isEmpty);
  });

  test('人物页：先叠加再过滤——把甲改成乙后，条目在乙那里出现、不在甲那里出现；合并后的人也找得到', () async {
    await cardPerson('小王', person: 'p2');
    await scene('s1', people: [([ref('小王', person: 'p2')], 'with')]);
    await scene('s2', title: '开会', ordinal: 1, people: [([ref('小王', person: 'p2')], 'mentioned')]);
    expect((await readPersonScenes(s, 'p2')).map((x) => (x.date, x.scene.id, x.role)), [(day, 's1', 'with'), (day, 's2', 'mentioned')]);
    await override('o1', 's1', 'set_people', [{'person_id': 'p3', 'role': 'with'}]);
    expect((await readPersonScenes(s, 'p2')).map((x) => x.scene.id), ['s2']);
    expect((await readPersonScenes(s, 'p4')).map((x) => (x.scene.id, x.role)), [('s1', 'with')], reason: 'p3 已并进 p4');
    expect(await readPersonScenes(s, 'p3'), isEmpty);
  });
}
