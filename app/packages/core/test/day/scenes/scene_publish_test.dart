// 全天整理 v2 的发布与生命周期（docs/day-layer-plan.md §4.2、§4.5、§4.6，D3d）。
import 'dart:convert';

import 'package:drift/native.dart';
import 'package:test/test.dart';
import 'package:timezone/data/latest.dart' as tzdata;
import 'package:zizhuan_core/assembly/assembly.dart';
import 'package:zizhuan_core/base/src/clock.dart';
import 'package:zizhuan_core/cards/src/cards.dart';
import 'package:zizhuan_core/day/src/scenes/scene_commands.dart';
import 'package:zizhuan_core/day/src/scenes/scene_lifecycle.dart';
import 'package:zizhuan_core/day/src/scenes/scene_publish.dart';
import 'package:zizhuan_core/day/src/scenes/scene_read.dart';
import 'package:zizhuan_core/infra/src/db/database.dart';
import 'package:zizhuan_core/infra/src/db/store.dart';

const day = '2026-11-14';
const text = '晚上和小王吃饭，然后去散步。明天交报告。'; // 小句 [0,8) [8,14) [14,20)

void main() {
  setUpAll(tzdata.initializeTimeZones);
  late AppDb db;
  late Store s;
  late FakeClock clock;
  late CardCommands cards;
  late String a;
  var serial = 0;

  Map<String, Object?> ref() => {'card': a, 'card_revision': 1, 'selectors': ['alias:小王'], 'pending': 'k-wang', 'surface': '小王'};
  Map<String, Object?> items({List<Map<String, Object?>>? timeline, List<Map<String, Object?>> plans = const [], List<Map<String, Object?>>? others, int rev = 1}) => {
        'v': 1, 'cards': {'c1': {'id': a, 'rev': rev}},
        'clauses': {'c1.1': ['c1', 0, 8], 'c1.2': ['c1', 8, 14], 'c1.3': ['c1', 14, 20]},
        'people': {'P1': {'name': '小王', 'refs': [ref()]}},
        'overview': {'text': '吃饭散步', 'sources': ['c1.1']},
        'timeline': timeline ??
            [
              {'title': '和小王吃饭', 'sources': ['c1.1'], 'people': [{'person': 'P1', 'role': 'with'}], 'slot': '晚上', 'slot_basis': 'stated', 'time': {}},
              {'title': '散步', 'sources': ['c1.2'], 'people': [], 'slot': '晚上', 'slot_basis': 'inferred', 'time': {}},
            ],
        'backstory': [], 'plans': plans, 'reflections': [], 'others': ?others, 'warnings': [],
      };
  Future<String> publish(Map<String, Object?> it, {bool others = true}) => s.tx(() => publishDayScenes(s, day, it, sourceHash: 'h', model: 'm', refreshOthers: others));
  Future<List<Row>> scenes() => s.q('SELECT id, kind, ordinal, title, revision, state FROM day_scenes ORDER BY kind, ordinal, id');
  Future<List<String>> sources(String scene) async =>
      [for (final r in await s.q('SELECT * FROM day_scene_sources WHERE scene_id=? ORDER BY card_id, span_start', [scene])) '${r['span_start']}-${r['span_end']}@${r['card_revision']}:${r['state']}'];
  Future<String> overrideState(String id) async => (await s.q('SELECT remap_state FROM day_scene_overrides WHERE id=?', [id])).single['remap_state'] as String;
  Future<String> lastOverride() async => (await s.q('SELECT id FROM day_scene_overrides ORDER BY created_utc_ms DESC, id DESC LIMIT 1')).single['id'] as String;

  setUp(() async {
    db = assembledDb(NativeDatabase.memory());
    clock = FakeClock(DateTime.utc(2026, 11, 14, 4).millisecondsSinceEpoch); // 上海 12:00
    s = assembledStore(db, clock, newId: () => 'id${(++serial).toString().padLeft(4, '0')}');
    cards = cardCommands(s);
    a = await cards.writeCard(text);
  });
  tearDown(() => db.close());

  group('发布', () {
    test('首次发布：条目、来源（相邻小句合并）、人物引用、发布记录与 v2 的一天总结', () async {
      final id = await publish(items(plans: [{'title': '交报告', 'sources': ['c1.3'], 'time_text': '明天'}],
          timeline: [{'title': '吃饭散步', 'sources': ['c1.1', 'c1.2'], 'people': [{'person': 'P1', 'role': 'with'}], 'slot': '晚上', 'slot_basis': 'stated', 'time': {}}]));
      final rows = await scenes();
      expect([for (final r in rows) (r['kind'], r['ordinal'], r['title'], r['revision'], r['state'])],
          [('plan', 0, '交报告', 1, 'active'), ('timeline', 0, '吃饭散步', 1, 'active')]);
      final meal = rows.last['id'] as String;
      expect(await sources(meal), ['0-14@1:ok']);
      final people = (await s.q('SELECT refs_json, role FROM day_scene_people WHERE scene_id=?', [meal])).single;
      expect([jsonDecode(people['refs_json'] as String), people['role']], [[ref()], 'with']);
      final pub = (await s.q('SELECT * FROM day_publishes')).single;
      expect([pub['id'], pub['logical_date'], jsonDecode(pub['card_revisions_json'] as String)], [id, day, {a: 1}]);
      final summary = jsonDecode((await s.q('SELECT items_json FROM day_summaries WHERE logical_date=?', [day])).single['items_json'] as String);
      expect(summary, {'v': 2, 'publish': id, 'overview': {'text': '吃饭散步', 'sources': ['c1.1']}, 'warnings': []});
      expect((await readEffectiveScenes(s, day)).map((x) => x.title), ['交报告', '吃饭散步']);
    });

    test('同来源重跑：id 不变、版本 +1、AI 字段更新', () async {
      await publish(items());
      final before = [for (final r in await scenes()) r['id']];
      await publish(items(timeline: [
        {'title': '和小王吃火锅', 'sources': ['c1.1'], 'people': [], 'slot': '晚上', 'slot_basis': 'stated', 'time': {}},
        {'title': '散步', 'sources': ['c1.2'], 'people': [], 'slot': '晚上', 'slot_basis': 'inferred', 'time': {}},
      ]));
      final after = await scenes();
      expect([for (final r in after) r['id']], before);
      expect([for (final r in after) (r['title'], r['revision'])], [('和小王吃火锅', 2), ('散步', 2)]);
    });

    test('带人工修改的条目被拆开：不继承、旧条目 gone、修改转 needs_review', () async {
      await publish(items(timeline: [{'title': '吃饭散步', 'sources': ['c1.1', 'c1.2'], 'people': [], 'slot': '晚上', 'slot_basis': 'stated', 'time': {}}]));
      final old = (await scenes()).single['id'] as String;
      await DaySceneCommands(s).setTitle(old, '晚饭后散步', expectedRevision: 1);
      final o = await lastOverride();
      await publish(items());
      final rows = await scenes();
      expect(rows.firstWhere((r) => r['id'] == old)['state'], 'gone');
      expect(rows.where((r) => r['state'] == 'active').map((r) => r['title']), ['和小王吃饭', '散步']);
      expect(await overrideState(o), 'needs_review');
    });

    test('带修改、同来源重跑：继承，修改照用', () async {
      await publish(items());
      final meal = (await scenes()).first['id'] as String;
      await DaySceneCommands(s).hide(meal, expectedRevision: 1);
      await publish(items());
      expect((await scenes()).first['id'], meal);
      expect(await overrideState(await lastOverride()), 'ok');
      expect((await readEffectiveScenes(s, day)).map((x) => x.title), ['散步']);
    });

    test('模型临时漏掉又找回：先 gone、修改转 needs_review；找回后 id 继承，锚点核对通过恢复 ok', () async {
      await publish(items());
      final meal = (await scenes()).first['id'] as String;
      await DaySceneCommands(s).setTitle(meal, '和小王吃晚饭', expectedRevision: 1);
      final o = await lastOverride();
      await publish(items(timeline: [{'title': '散步', 'sources': ['c1.2'], 'people': [], 'slot': '晚上', 'slot_basis': 'inferred', 'time': {}}]));
      expect([(await scenes()).firstWhere((r) => r['id'] == meal)['state'], await overrideState(o)], ['gone', 'needs_review']);
      await publish(items());
      expect((await scenes()).firstWhere((r) => r['id'] == meal)['state'], 'active');
      expect(await overrideState(o), 'ok');
      expect((await readEffectiveScenes(s, day)).first.title, '和小王吃晚饭');
    });

    test('"他自己的事"这组本次不刷新：保留上次的，不标 gone', () async {
      await publish(items(others: [{'title': '小王去面试', 'sources': ['c1.3'], 'people': [{'person': 'P1', 'role': 'subject'}]}]));
      final others = (await scenes()).firstWhere((r) => r['kind'] == 'others');
      await publish(items(), others: false);
      final kept = (await scenes()).firstWhere((r) => r['kind'] == 'others');
      expect([kept['id'], kept['state'], kept['revision']], [others['id'], 'active', 1]);
      await publish(items(others: []));
      expect((await scenes()).firstWhere((r) => r['kind'] == 'others')['state'], 'gone', reason: '合法的空数组会刷新');
    });

    test('发布重核：快照里的卡片版本变了 → 不是当前快照', () async {
      expect(await daySnapshotCurrent(s, items()), isTrue);
      await cards.editCard(a, '今天$text', expectedRevision: 1);
      expect(await daySnapshotCurrent(s, items()), isFalse);
      expect(await daySnapshotCurrent(s, items(rev: 2)), isTrue);
    });
  });

  group('生命周期', () {
    test('改正文：来源与锚点搬到新坐标、跟到新版本；原文没了的来源标失效', () async {
      await publish(items());
      final meal = (await scenes()).first['id'] as String, walk = (await scenes()).last['id'] as String;
      await DaySceneCommands(s).setTitle(meal, '吃饭', expectedRevision: 1);
      await cards.editCard(a, '今天$text', expectedRevision: 1);
      expect([await sources(meal), await sources(walk)], [['2-10@2:ok'], ['10-16@2:ok']]);
      final anchor = (jsonDecode((await s.q('SELECT anchor_json FROM day_scene_overrides')).single['anchor_json'] as String) as List).single as Map;
      expect([anchor['span_start'], anchor['span_end'], anchor['card_revision'], anchor['text']], [2, 10, 2, '晚上和小王吃饭，']);
      await cards.editCard(a, '明天交报告。', expectedRevision: 2);
      expect([await sources(meal), await sources(walk)], [['2-10@2:stale'], ['10-16@2:stale']]);
      expect((await readEffectiveScenes(s, day)).every((x) => x.stale), isTrue);
    });

    test('改输入时间：同一天只跟到新版本；跨到别的日子标失效', () async {
      await publish(items());
      final meal = (await scenes()).first['id'] as String;
      await cards.editInputTime(a, DateTime.utc(2026, 11, 14, 2).millisecondsSinceEpoch, expectedRevision: 1); // 上海 10:00，同一天
      expect(await sources(meal), ['0-8@2:ok']);
      await cards.editInputTime(a, DateTime.utc(2026, 11, 13, 6).millisecondsSinceEpoch, expectedRevision: 2); // 跨到 11-13
      expect(await sources(meal), ['0-8@2:stale']);
    });

    test('彻底删除：来源随卡片删除；锚点原文清空，全部锚点都在这张卡上的修改标 orphaned', () async {
      await publish(items());
      final meal = (await scenes()).first['id'] as String;
      await DaySceneCommands(s).hide(meal, expectedRevision: 1);
      await cards.deleteCard(a);
      await cards.purgeCard(a);
      expect(await s.q('SELECT * FROM day_scene_sources'), isEmpty);
      final o = (await s.q('SELECT anchor_json, remap_state FROM day_scene_overrides')).single;
      expect(o['remap_state'], 'orphaned');
      expect((jsonDecode(o['anchor_json'] as String) as List).single, allOf(containsPair('text', ''), containsPair('before', ''), containsPair('after', ''), containsPair('card_id', a)));
    });

    test('gone 满 90 天、没有未撤销修改的条目清理（连同已撤销的修改）；有未撤销修改的保留', () async {
      await publish(items());
      final rows = await scenes();
      final meal = rows.first['id'] as String, walk = rows.last['id'] as String;
      final c = DaySceneCommands(s);
      await c.setTitle(meal, '改过', expectedRevision: 1);
      await c.discard([await lastOverride()]);
      await c.hide(walk, expectedRevision: 1);
      await publish(items(timeline: []));
      clock.ms += goneRetentionMs + 1;
      expect(await purgeGoneDayScenes(s), 1);
      expect([for (final r in await scenes()) r['id']], [walk]);
      expect(await s.q('SELECT * FROM day_scene_overrides WHERE scene_id=?', [meal]), isEmpty);
    });
  });
}
