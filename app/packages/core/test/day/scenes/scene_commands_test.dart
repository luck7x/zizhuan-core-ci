// 全天整理 v2 条目的人工修改命令与撤销（docs/day-layer-plan.md §4.3、§4.4，D3c）。
import 'dart:convert';

import 'package:drift/native.dart';
import 'package:test/test.dart';
import 'package:zizhuan_core/assembly/assembly.dart';
import 'package:zizhuan_core/base/src/clock.dart';
import 'package:zizhuan_core/day/src/scenes/scene_commands.dart';
import 'package:zizhuan_core/day/src/scenes/scene_read.dart';
import 'package:zizhuan_core/infra/src/commands/command_log.dart';
import 'package:zizhuan_core/infra/src/db/database.dart';
import 'package:zizhuan_core/infra/src/db/store.dart';
import 'package:zizhuan_core/legacy/extraction/src/corrections/undo.dart';

import '../../support/sample.dart';

const day = '2026-11-14';

void main() {
  late AppDb db;
  late Store s;
  late DaySceneCommands c;
  late UndoCommands undo;
  var serial = 0;

  Future<void> scene(String id, {String card = 'c1', int start = 0, int end = 7, String title = '吃饭'}) async {
    await s.x("INSERT INTO day_scenes (id,logical_date,kind,ordinal,title,time_json,publish_id,state) VALUES (?,?,'timeline',0,?,'{}','pub','active')", [id, day, title]);
    await s.x('INSERT INTO day_scene_sources (scene_id,card_id,card_revision,span_start,span_end) VALUES (?,?,1,?,?)', [id, card, start, end]);
  }

  Future<EffectiveScene?> view(String id, {bool hidden = true}) async => (await readEffectiveScenes(s, day, includeHidden: hidden)).where((x) => x.id == id).firstOrNull;
  Future<List<String>> rows(String scene) async =>
      [for (final r in await s.q('SELECT id FROM day_scene_overrides WHERE scene_id=? AND revoked_utc_ms IS NULL ORDER BY created_utc_ms, id', [scene])) r['id'] as String];
  Matcher rejected(String reason) => throwsA(isA<CommandRejected>().having((e) => e.reason, 'reason', reason));

  setUp(() async {
    db = assembledDb(NativeDatabase.memory());
    final clock = FakeClock(1000);
    s = assembledStore(db, clock, newId: () => 'id${(++serial).toString().padLeft(4, '0')}');
    for (final statement in sampleSql.split(';\n').where((x) => x.trim().isNotEmpty)) {
      await db.customStatement(statement);
    }
    await s.x("INSERT INTO people(id,display_name,palette_id,confirmed_utc_ms) VALUES ('p2','小王',4,1), ('p3','老李',5,1), ('p4','李老师',6,1), ('p5','旧同事',7,1)");
    await s.x("UPDATE people SET merged_into='p4' WHERE id='p3'");
    await s.x("UPDATE people SET archived_utc_ms=1 WHERE id='p5'");
    await s.x("INSERT INTO day_publishes (id,logical_date,format,source_hash,card_revisions_json,published_utc_ms) VALUES ('pub',?,2,'h','{}',1)", [day]);
    await scene('s1');
    await scene('s2', card: 'c2', start: 0, end: 3, title: '跑参数');
    c = DaySceneCommands(s);
    undo = UndoCommands(s);
  });
  tearDown(() => db.close());

  group('场景编辑', () {
    test('改标题：显示人工标题；锚点记下出处原文、前后文与版本', () async {
      await c.setTitle('s1', '  和小张吃饭 ', expectedRevision: 1);
      expect([(await view('s1'))!.title, (await view('s1'))!.titleEdited], ['和小张吃饭', true]);
      final row = (await s.q('SELECT * FROM day_scene_overrides')).single;
      expect(jsonDecode(row['anchor_json'] as String), [
        {'card_id': 'c1', 'card_revision': 1, 'span_start': 0, 'span_end': 7, 'text': '晚上跟小张吃饭', 'before': '', 'after': ''},
      ]);
      expect([row['operation'], jsonDecode(row['value_json'] as String), row['remap_state'], row['base_scene_revision']], ['set_title', {'title': '和小张吃饭'}, 'ok', 1]);
    });

    test('前置条件：版本不符、条目 gone、出处卡片都删了 → stale；不存在 → not_found；值不合格 → invalid', () async {
      await expectLater(c.setTitle('s1', '新标题', expectedRevision: 2), rejected('stale'));
      await expectLater(c.setTitle('nope', '新标题', expectedRevision: 1), rejected('not_found'));
      await expectLater(c.setTitle('s1', '   ', expectedRevision: 1), rejected('invalid'));
      await s.x("UPDATE day_scenes SET state='gone', gone_since_utc_ms=5 WHERE id='s1'");
      await expectLater(c.hide('s1', expectedRevision: 1), rejected('stale'));
      await s.x("UPDATE cards SET deleted_utc_ms=1, purge_after_utc_ms=2 WHERE id='c2'");
      await expectLater(c.hide('s2', expectedRevision: 1), rejected('stale'));
      expect(await s.q('SELECT * FROM day_scene_overrides'), isEmpty);
      expect(await s.q('SELECT * FROM command_log WHERE kind GLOB \'*DayScene*\''), isEmpty, reason: '拒绝的命令不留日志');
    });

    test('出处改过的条目（陈旧）：只能隐藏，不能改标题、改人物', () async {
      await s.x("UPDATE cards SET revision=2 WHERE id='c1'");
      await expectLater(c.setTitle('s1', '新标题', expectedRevision: 1), rejected('stale'));
      await expectLater(c.setPeople('s1', [{'person_id': 'p2', 'role': 'with'}], expectedRevision: 1), rejected('stale'));
      await c.hide('s1', expectedRevision: 1);
      expect((await view('s1'))!.hidden, isTrue);
    });

    test('改人物：已确认的人按合并链；已归档、不存在 → no_person；称呼的出处须是这一天的卡', () async {
      await c.setPeople('s1', [{'person_id': 'p3', 'role': 'with'}], expectedRevision: 1);
      expect((await view('s1'))!.people, [(personId: 'p4', text: '李老师', role: 'with')]);
      await expectLater(c.setPeople('s1', [{'person_id': 'p5', 'role': 'with'}], expectedRevision: 1), rejected('no_person'));
      await expectLater(c.setPeople('s1', [{'person_id': 'zz', 'role': 'with'}], expectedRevision: 1), rejected('no_person'));
      Map<String, Object?> ref(String card) => {'card': card, 'card_revision': 1, 'selectors': ['alias:小周'], 'pending': 'k', 'surface': '小周'};
      await expectLater(c.setPeople('s1', [{'ref': ref('c3'), 'role': 'with'}], expectedRevision: 1), rejected('invalid'), reason: 'c3 是 11-15 的卡');
      await c.setPeople('s1', [{'ref': ref('c1'), 'role': 'mentioned'}], expectedRevision: 1);
      expect((await view('s1'))!.people, [(personId: null, text: '小周', role: 'mentioned')]);
      await expectLater(c.setPeople('s1', [{'person_id': 'p2', 'role': 'subject'}], expectedRevision: 1), rejected('invalid'));
    });
  });

  group('覆盖管理', () {
    test('隐藏后"恢复"= 丢弃隐藏；丢弃已撤销的 → stale；可跨条目一次丢弃', () async {
      await c.hide('s1', expectedRevision: 1);
      await c.hide('s2', expectedRevision: 1);
      expect((await readEffectiveScenes(s, day)), isEmpty);
      final hides = [...await rows('s1'), ...await rows('s2')];
      await c.discard(hides);
      expect((await readEffectiveScenes(s, day)).map((x) => x.id), ['s1', 's2']);
      await expectLater(c.discard([hides.first]), rejected('stale'));
      await expectLater(c.discard(const []), rejected('not_found'));
    });

    test('恢复这条：撤回全部未撤销修改（含 needs_review / orphaned），显示最新 AI 结果；没有修改 → empty', () async {
      await c.setTitle('s1', '改过', expectedRevision: 1);
      await c.hide('s1', expectedRevision: 1);
      await s.x("UPDATE day_scene_overrides SET remap_state='needs_review' WHERE operation='hide'");
      await s.x("UPDATE day_scenes SET title='新的 AI 标题', revision=2 WHERE id='s1'");
      await c.resetScene('s1');
      expect(await rows('s1'), isEmpty);
      expect([(await view('s1'))!.title, (await view('s1'))!.titleEdited], ['新的 AI 标题', false]);
      await expectLater(c.resetScene('s1'), rejected('empty'));
      await expectLater(c.resetScene('nope'), rejected('not_found'));
    });

    test('丢弃不要求条目 active（gone 条目上的"找不到位置的修改"）', () async {
      await c.setTitle('s1', '改过', expectedRevision: 1);
      await s.x("UPDATE day_scenes SET state='gone', gone_since_utc_ms=5 WHERE id='s1'");
      await s.x("UPDATE day_scene_overrides SET remap_state='needs_review'");
      await c.discard(await rows('s1'));
      expect(await rows('s1'), isEmpty);
    });
  });

  group('撤销', () {
    test('撤销改标题：回到 AI 标题；撤销丢弃：修改回来', () async {
      final set = await c.setTitle('s1', '改过', expectedRevision: 1);
      await undo.undo(set);
      expect((await view('s1'))!.title, '吃饭');
      await c.hide('s2', expectedRevision: 1);
      final discard = await c.discard(await rows('s2'));
      await undo.undo(discard);
      expect((await view('s2'))!.hidden, isTrue);
    });

    test('撤销链：改标题 → 恢复这条；先撤销改标题被拒（later_changes），撤销恢复后标题回来，再撤销改标题', () async {
      final set = await c.setTitle('s1', '改过', expectedRevision: 1);
      final reset = await c.resetScene('s1');
      await expectLater(undo.undo(set), rejected('later_changes'));
      await undo.undo(reset);
      expect((await view('s1'))!.title, '改过');
      await undo.undo(set);
      expect((await view('s1'))!.title, '吃饭');
    });

    test('一起撤销后续命令（includeLater）', () async {
      final set = await c.setTitle('s1', '改过', expectedRevision: 1);
      await c.discard(await rows('s1'));
      await undo.undo(set, includeLater: true);
      expect([(await view('s1'))!.title, await rows('s1')], ['吃饭', isEmpty]);
    });

    test('涉及的修改已被清理（gone 条目清理）→ 撤销 stale', () async {
      final set = await c.setTitle('s1', '改过', expectedRevision: 1);
      final discard = await c.discard(await rows('s1'));
      await s.x('DELETE FROM day_scene_overrides');
      await expectLater(undo.undo(discard), rejected('stale'));
      await expectLater(undo.undo(set, includeLater: true), rejected('stale'));
    });
  });
}
