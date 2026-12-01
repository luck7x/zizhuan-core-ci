import 'dart:convert';
import 'dart:io';

import 'package:drift/native.dart';
import 'package:test/test.dart';
import 'package:timezone/data/latest.dart' as tzdata;
import 'package:zizhuan_core/cards/src/cards.dart';
import 'package:zizhuan_core/people/src/commands/people.dart';
import 'package:zizhuan_core/legacy/extraction/src/corrections/undo.dart';
import 'package:zizhuan_core/base/src/clock.dart';
import 'package:zizhuan_core/infra/src/db/database.dart';
import 'package:zizhuan_core/people/src/domain/identity.dart';
import 'package:zizhuan_core/base/src/text/text_mapping.dart';
import 'package:zizhuan_core/legacy/extraction/src/pipeline/runner.dart';
import 'package:zizhuan_core/infra/src/db/store.dart';
import 'package:zizhuan_core/legacy/extraction/src/projection/rebuild.dart';

import '../../../people/people_test.dart' show extraction, person, mention;
import '../pipeline_test.dart' show FakeExtractor;
import 'targets.dart';
import 'package:zizhuan_core/infra/src/commands/command_log.dart';
import 'package:zizhuan_core/assembly/assembly.dart';
import '../../../support/convert_check.dart';

void main() {
  setUpAll(tzdata.initializeTimeZones);
  final schema = jsonDecode(File('../../../lab/model-contract/extract_v3.schema.json').readAsStringSync()) as Map;
  late AppDb db;
  late Store s;
  late FakeClock clock;
  late CardCommands cards;
  late FakeExtractor fx;
  late Runner runner;

  setUp(() {
    db = assembledDb(NativeDatabase.memory());
    clock = FakeClock(DateTime.utc(2026, 11, 16, 12).millisecondsSinceEpoch);
    var serial = 0;
    s = assembledStore(db, clock, newId: () => 't${(++serial).toString().padLeft(6, '0')}');
    cards = cardCommands(s);
    fx = FakeExtractor();
    runner = Runner(s, fx, schema);
  });
  tearDown(() => db.close());
  tearDown(() => checkPeopleConversion(s)); // 第 5 步对拍；后注册的先执行，在关库之前

  Future<String> publish(String text, Map raw) async {
    final c = await cards.writeCard(text);
    fx.script.add((_) => (error: null, raw: raw));
    expect(await runner.runNext(), RunResult.done);
    return c;
  }
  Future<String> simple() => publish('小张来了。', extraction('小张来了。', [person('p', '小张')], [[mention('p')]]));
  Future<Row> card(String c) async => (await s.q('SELECT * FROM cards WHERE id=?', [c])).single;
  Future<List<Row>> events(String c) => s.q('SELECT * FROM events WHERE card_id=? ORDER BY ordinal', [c]);
  Future<List<Row>> mentions(String c) => s.q('SELECT e.ordinal, m.person_id, m.pending_key AS pending_person_key, m.role, m.surface, m.descriptor, m.source '
      'FROM card_people m JOIN events e ON e.event_key=m.evidence_key WHERE e.card_id=? ORDER BY e.ordinal, m.surface, m.person_id', [c]);
  Future<List<Row>> pending(String c) => s.q('SELECT * FROM pending_confirmations WHERE card_id=? ORDER BY id', [c]);
  Future<List<Row>> overrides(String c) => s.q("SELECT * FROM card_person_overrides WHERE card_id=? AND target_kind IN ('mention','mention_add') ORDER BY created_utc_ms, id", [c]);
  Future<void> addPerson(String id) => s.x('INSERT INTO people (id, display_name, palette_id, confirmed_utc_ms) VALUES (?, ?, 0, ?)', [id, '人物$id', s.now]);
  Future<void> alias(String id, String name) => s.x("INSERT INTO person_aliases (id, person_id, alias, alias_norm, source, created_utc_ms) VALUES (?, ?, ?, ?, 'user', ?)",
      [s.newId(), id, name, normalizePersonText(name), s.now]);
  Future<void> rebuild(String c) => s.tx(() => rebuildProjection(s, c));
  Future<void> rerun(String c, String text, Map raw, {bool edit = false}) async {
    if (edit) {
      await cards.editCard(c, text, expectedRevision: (await card(c))['revision'] as int);
    } else {
      await cards.reanalyze(c);
    }
    fx.script.add((_) => (error: null, raw: raw));
    expect(await runner.runNext(), RunResult.done);
  }
  Future<String> change(String c, String signature, {List<String>? keys, String? personId, String? role, bool delete = false}) async {
    final k = await card(c);
    return personCorrections(s).overrideMention(c, await rowTargets(s, keys ?? [(await events(c)).first['event_key'] as String], signature),
        personId: personId, role: role, delete: delete, expectedRevision: k['revision'] as int, expectedRunId: k['current_run_id'] as String);
  }
  Future<String> add(String c, String personId, String role) async {
    final k = await card(c);
    return personCorrections(s).addMention(c, (await events(c)).first['event_key'] as String, personId, role,
        expectedRevision: k['revision'] as int, expectedRunId: k['current_run_id'] as String);
  }
  Future<String> dump() async {
    final tables = await s.q("SELECT name FROM sqlite_master WHERE type='table' AND name NOT LIKE 'sqlite_%' AND name NOT GLOB 'search_index*' AND name<>'search_dirty' ORDER BY name");
    return jsonEncode({for (final t in tables) t['name'] as String: await s.q('SELECT * FROM "${t['name']}" ORDER BY rowid')});
  }
  Matcher rejected(String reason) => throwsA(isA<CommandRejected>().having((e) => e.reason, 'reason', reason));
  Future<void> unchanged(Future<Object?> Function() action, String reason) async {
    final before = await dump();
    await expectLater(action(), rejected(reason));
    expect(await dump(), before);
  }

  test('第 11 轮必须改1：角色纠正→不是人名→撤销，原角色及全部 ok 状态恢复', () async {
    final c = await simple();
    await change(c, 'alias:小张', role: 'participant');
    final p = (await pending(c)).single;
    final denied = await peopleCommands(s).confirmPerson(p['id'] as String, const NotAPerson(), generation: 1);
    expect(await mentions(c), isEmpty);
    expect((await overrides(c)).map((o) => o['remap_state']).toSet(), {'ok'});
    await UndoCommands(s).undo(denied.commandId);
    expect((await mentions(c)).single['role'], 'participant');
    expect((await overrides(c)).map((o) => o['remap_state']).toSet(), {'ok'});
  });

  test('NotAPerson 同一规范写法的全半角原文逐事件写 alias 删除，撤销不丢角色', () async {
    const text = 'Ａ来了。A走了。';
    final c = await publish(text, extraction(text, [person('a', 'Ａ'), person('b', 'A')], [[mention('a')], [mention('b')]]));
    final k = await card(c), targets = [for (final event in await events(c)) (eventKey: event['event_key'] as String, selector: 'alias:A')];
    await personCorrections(s).overrideMention(c, targets, role: 'participant', expectedRevision: 1, expectedRunId: k['current_run_id'] as String);
    final p = (await pending(c)).single;
    final denied = await peopleCommands(s).confirmPerson(p['id'] as String, const NotAPerson(), generation: 1);
    final deletions = await s.q('SELECT * FROM card_person_overrides WHERE origin_command_id=? ORDER BY anchor_start', [denied.commandId]);
    expect(deletions.map((o) => o['anchor_text']), ['Ａ', 'A']);
    expect(deletions.map((o) => o['target_signature']).toSet(), {'alias:A'});
    expect(deletions.map((o) => o['remap_state']).toSet(), {'ok'});
    await UndoCommands(s).undo(denied.commandId);
    expect((await mentions(c)).map((m) => m['role']), ['participant', 'participant']);
  });

  test('第 11 轮必须改2a：补 P→换成 Q→再补 P，两个对象及人物均保留', () async {
    await addPerson('P'); await addPerson('Q');
    final c = await publish('天气好。', extraction('天气好。', [], [[]]));
    await add(c, 'P', 'mentioned');
    final firstId = (await overrides(c)).single['id'];
    await change(c, 'person:P', personId: 'Q');
    await add(c, 'P', 'participant');
    expect((await mentions(c)).map((m) => m['person_id']).toSet(), {'P', 'Q'});
    final projected = await s.q('SELECT person_id, selectors FROM card_people ORDER BY person_id');
    expect((jsonDecode(projected.last['selectors'] as String) as List), ['add:$firstId']);
    expect((await overrides(c)).map((o) => o['remap_state']).toSet(), {'ok'});
  });

  test('第 11 轮必须改2b：A 换成已有 B 合并，整行改角色逐个定位，reset 整行恢复', () async {
    await addPerson('A'); await addPerson('B'); await alias('A', '小张'); await alias('B', '小李');
    const text = '小张和小李聊天。';
    final c = await publish(text, extraction(text, [person('a', '小张'), person('b', '小李')], [[mention('a'), mention('b')]]));
    await change(c, 'person:A', personId: 'B');
    expect(await mentions(c), hasLength(1));
    expect(jsonDecode((await s.q('SELECT selectors FROM card_people')).single['selectors'] as String), ['alias:小张', 'alias:小李']);
    final modified = await change(c, 'person:B', role: 'participant');
    expect(await s.q('SELECT id FROM card_person_overrides WHERE origin_command_id=?', [modified]), hasLength(2));
    expect((await mentions(c)).single['role'], 'participant');
    expect((await overrides(c)).map((o) => o['remap_state']).toSet(), {'ok'});
    final k = await card(c), targets = await rowTargets(s, [(await events(c)).single['event_key'] as String], 'person:B');
    await personCorrections(s).resetOverrides(c, targets, expectedRevision: 1, expectedRunId: k['current_run_id'] as String);
    expect((await mentions(c)).map((m) => m['person_id']).toSet(), {'A', 'B'});
    expect((await mentions(c)).map((m) => m['role']).toSet(), {'mentioned'});
  });

  test('第 11 轮必须改3：补人被后续修改依赖，includeLater 全撤且其它卡同人不受影响', () async {
    await addPerson('P');
    final c = await publish('天气好。', extraction('天气好。', [], [[]]));
    final before = await mentions(c);
    final beforeEvents = await events(c), beforePending = await pending(c), beforeCard = await card(c);
    final first = await add(c, 'P', 'mentioned');
    final second = await change(c, 'person:P', role: 'participant');
    final other = await publish('天气好。', extraction('天气好。', [], [[]]));
    final otherCommand = await add(other, 'P', 'participant');
    await unchanged(() => UndoCommands(s).undo(first), 'later_changes');
    final undoId = await UndoCommands(s).undo(first, includeLater: true);
    final args = jsonDecode((await s.q('SELECT args_json FROM command_log WHERE id=?', [undoId])).single['args_json'] as String) as Map;
    expect(args['commandIds'], [second, first]);
    expect(await mentions(c), before);
    expect(await events(c), beforeEvents);
    expect(await pending(c), beforePending);
    expect(await s.q('SELECT a.* FROM (SELECT m0.id AS mention_id, j.value ->> 0 AS span_start, j.value ->> 1 AS span_end FROM card_people m0, json_each(m0.spans_json) j) a JOIN card_people m ON m.id=a.mention_id JOIN events e ON e.event_key=m.evidence_key WHERE e.card_id=?', [c]), isEmpty);
    expect(await card(c), beforeCard);
    expect((await mentions(other)).single['person_id'], 'P');
    expect((await s.q('SELECT undone_utc_ms FROM command_log WHERE id=?', [otherCommand])).single['undone_utc_ms'], isNull);
    expect((await overrides(c)).map((o) => o['remap_state']).toSet(), {'ok'});
  });

  test('模型同写法说明变化不影响 alias 纠正定位', () async {
    final c = await simple();
    await change(c, 'alias:小张', role: 'participant');
    await rerun(c, '小张来了。', extraction('小张来了。', [person('p', '小张', '新说明')], [[mention('p')]]));
    expect((await mentions(c)).single['role'], 'participant');
    expect((await mentions(c)).single['descriptor'], '新说明');
    expect((await overrides(c)).single['remap_state'], 'ok');
  });

  test('只删同一 pending key 的部分事件，待确认仍 open 且 payload 只含剩余事件', () async {
    const text = '小张来了。小张走了。';
    final c = await publish(text, extraction(text, [person('p', '小张')], [[mention('p')], [mention('p')]]));
    final old = (await pending(c)).single;
    await change(c, 'alias:小张', keys: [(await events(c)).first['event_key'] as String], delete: true);
    final p = (await pending(c)).single, payload = jsonDecode(p['payload_json'] as String) as Map;
    expect([p['id'], p['state']], [old['id'], 'open']);
    expect(payload['segment_texts'], ['小张走了。']);
    expect((await mentions(c)).single['ordinal'], 1);
  });

  for (final bothEdited in [false, true]) {
    test('输出合并角色：${bothEdited ? '都改过时 participant 优先' : '一个对象改成 mentioned 优先于未改的 participant'}', () async {
      await addPerson('P'); await alias('P', '小张'); await alias('P', '小李');
      const text = '小张和小李聊天。';
      final c = await publish(text, extraction(text, [person('a', '小张'), person('b', '小李')], [[mention('a'), mention('b', 'participant')]]));
      await change(c, 'alias:小张', role: 'mentioned');
      expect((await mentions(c)).single['role'], 'mentioned');
      expect((await mentions(c)).single['source'], 'user');
      if (bothEdited) {
        await change(c, 'alias:小李', role: 'participant');
        expect((await mentions(c)).single['role'], 'participant');
      }
      expect(jsonDecode((await s.q('SELECT selectors FROM card_people')).single['selectors'] as String), ['alias:小张', 'alias:小李']);
    });
  }

  test('新 API 拒绝不在投影的定位目标，任一无效目标使批量命令完全不写库', () async {
    final c = await simple(), event = (await events(c)).single['event_key'] as String, run = (await card(c))['current_run_id'] as String;
    for (final invalid in ['person:P', 'pending:old', 'add:missing', 'alias:不存在']) {
      final targets = [(eventKey: event, selector: 'alias:小张'), (eventKey: event, selector: invalid)];
      await unchanged(() => personCorrections(s).overrideMention(c, targets, role: 'participant', expectedRevision: 1, expectedRunId: run), 'not_found');
      await unchanged(() => personCorrections(s).resetOverrides(c, targets, expectedRevision: 1, expectedRunId: run), 'not_found');
      await unchanged(() => personCorrections(s).previewReset(c, targets), 'not_found');
    }
    await unchanged(() => personCorrections(s).overrideMention(c, [], role: 'participant', expectedRevision: 1, expectedRunId: run), 'not_found');
    await unchanged(() => personCorrections(s).resetOverrides(c, [], expectedRevision: 1, expectedRunId: run), 'not_found');
    await unchanged(() => personCorrections(s).previewReset(c, []), 'not_found');
  });

  test('C7 换人只写 person_id，保留全部原文位置，source=user，未解析待确认过期', () async {
    await addPerson('P');
    const text = '小张找小张。';
    final c = await publish(text, extraction(text, [person('p', '小张')], [[mention('p')]]));
    final id = await change(c, 'alias:小张', personId: 'P');
    expect((await mentions(c)).single, allOf(containsPair('person_id', 'P'), containsPair('pending_person_key', null), containsPair('source', 'user')));
    final o = (await overrides(c)).single;
    expect(jsonDecode(o['value_json'] as String), {'person_id': 'P'});
    expect([o['origin_command_id'], o['anchor_start'], o['anchor_end'], o['anchor_text']], [id, 0, 2, '小张']);
    expect(await s.q('SELECT span_start, span_end FROM (SELECT m0.id AS mention_id, j.value ->> 0 AS span_start, j.value ->> 1 AS span_end FROM card_people m0, json_each(m0.spans_json) j) ORDER BY span_start'), [{'span_start': 0, 'span_end': 2}, {'span_start': 3, 'span_end': 5}]);
    expect((await pending(c)).single['state'], 'expired');
    expect((await s.q('SELECT kind, card_id FROM command_log')).single, {'kind': 'overrideMention', 'card_id': c});
  });

  test('C7 改角色可撤销，恢复业务字段及同一待确认行', () async {
    final c = await simple(), before = await mentions(c), pendingBefore = await pending(c);
    final id = await change(c, 'alias:小张', role: 'participant');
    expect((await mentions(c)).single['role'], 'participant');
    expect((await mentions(c)).single['source'], 'user');
    expect(jsonDecode((await overrides(c)).single['value_json'] as String), {'role': 'participant'});
    final undoId = await UndoCommands(s).undo(id);
    expect(await mentions(c), before);
    expect(await pending(c), pendingBefore);
    expect((await overrides(c)).single['revoked_by_command_id'], undoId);
  });

  test('C7 删除后重建及同 revision 重识别不再出现，撤销恢复 AI 提及', () async {
    final c = await simple();
    final id = await change(c, 'alias:小张', delete: true);
    expect(await mentions(c), isEmpty);
    expect((await pending(c)).single['state'], 'expired');
    expect((await overrides(c)).single['value_json'], isNull);
    await rebuild(c);
    expect(await mentions(c), isEmpty);
    await rerun(c, '小张来了。', extraction('小张来了。', [person('p', '小张')], [[mention('p')]]));
    expect(await mentions(c), isEmpty);
    expect((await overrides(c)).single['remap_state'], 'ok');
    await UndoCommands(s).undo(id);
    expect((await mentions(c)).single['source'], 'ai');
    expect((await pending(c)).single['state'], 'open');
  });

  test('两个事件中同一人一次改角色：一条日志、两条覆盖、一次撤销全部恢复', () async {
    const text = '小张来了。小张走了。';
    final c = await publish(text, extraction(text, [person('p', '小张')], [[mention('p')], [mention('p')]]));
    final before = await mentions(c), keys = [for (final e in await events(c)) e['event_key'] as String];
    final id = await change(c, 'alias:小张', keys: keys, role: 'participant');
    expect((await mentions(c)).map((m) => m['role']), ['participant', 'participant']);
    expect(await s.q('SELECT id FROM command_log'), [{'id': id}]);
    expect((await overrides(c)).map((o) => o['origin_command_id']), [id, id]);
    expect((await overrides(c)).map((o) => o['anchor_start']), [0, 5]);
    await UndoCommands(s).undo(id);
    expect(await mentions(c), before);
  });

  test('先改角色再确认人物：alias 定位不随 binding 改变，角色和历史签名都保留', () async {
    await addPerson('P');
    final c = await simple(), signature = 'alias:小张';
    await change(c, signature, role: 'participant');
    final p = (await pending(c)).single;
    await peopleCommands(s).confirmPerson(p['id'] as String, const ExistingPerson('P', remember: false), generation: 1);
    expect((await mentions(c)).single, allOf(containsPair('person_id', 'P'), containsPair('role', 'participant'), containsPair('source', 'user')));
    expect((await overrides(c)).single['target_signature'], signature);
  });

  test('A 并入 B 后针对 A 的覆盖作用于 B，历史签名与覆盖值不改写', () async {
    await addPerson('A');
    await addPerson('B');
    await alias('A', '小张');
    final c = await simple();
    await change(c, 'person:A', role: 'participant');
    final before = await overrides(c);
    await s.x("UPDATE people SET merged_into='B' WHERE id='A'");
    await rebuild(c);
    expect((await mentions(c)).single['person_id'], 'B');
    expect((await mentions(c)).single['role'], 'participant');
    expect(await overrides(c), before);
  });

  test('C7/C8 的人物参数沿合并链绑定到末端，补人用最终人物签名', () async {
    await addPerson('A');
    await addPerson('B');
    await s.x("UPDATE people SET merged_into='B' WHERE id='A'");
    final c = await simple();
    await change(c, 'alias:小张', personId: 'A');
    expect((await mentions(c)).single['person_id'], 'B');
    final other = await publish('天气好。', extraction('天气好。', [], [[]]));
    await add(other, 'A', 'participant');
    expect((await mentions(other)).single['person_id'], 'B');
    expect((await overrides(other)).single['target_signature'], 'person:B');
  });

  for (final deleting in [true, false]) {
    test('C7 ${deleting ? '删除' : '换走'}上下文人物后，泛称不得继续依据该人自动绑定', () async {
      for (final id in ['X', 'Y', 'T']) { await addPerson(id); }
      await alias('X', '小张');
      await s.x("INSERT INTO person_aliases (id, person_id, alias, alias_norm, scope, context_person_id, source, created_utc_ms) VALUES (?, 'T', '老师', '老师', 'with_context', 'X', 'user', ?)", [s.newId(), s.now]);
      const text = '小张和老师聊天。';
      final c = await publish(text, extraction(text, [person('x', '小张'), person('t', '老师')], [[mention('x'), mention('t')]]));
      expect((await mentions(c)).singleWhere((m) => m['surface'] == '老师')['person_id'], 'T');
      late String commandId;
      if (deleting) {
        commandId = await change(c, 'person:X', delete: true);
      } else {
        commandId = await change(c, 'person:X', personId: 'Y');
      }
      expect((await mentions(c)).singleWhere((m) => m['surface'] == '老师')['person_id'], isNull);
      expect((await pending(c)).single['state'], 'open');
      await UndoCommands(s).undo(commandId);
      expect((await mentions(c)).singleWhere((m) => m['surface'] == '老师')['person_id'], 'T');
      expect((await pending(c)).single['state'], 'expired');
    });
  }

  test('同目标先改角色再换人，字段合并；之后用有效人物签名继续改仍作用于原对象', () async {
    await addPerson('P');
    final c = await simple(), signature = 'alias:小张';
    await change(c, signature, role: 'participant');
    final last = await change(c, signature, personId: 'P');
    expect((await mentions(c)).single, allOf(containsPair('person_id', 'P'), containsPair('role', 'participant')));
    await change(c, 'person:P', role: 'mentioned');
    expect((await mentions(c)).single['role'], 'mentioned');
    expect((await overrides(c)).map((o) => o['remap_state']).toSet(), {'ok'});
    expect((await s.q('SELECT value_json FROM card_person_overrides WHERE origin_command_id=?', [last])).single['value_json'], jsonEncode({'person_id': 'P'}));
  });

  test('AI 观察不再出现时选择器 0 匹配进入 review，重复重建不写回', () async {
    final c = await simple();
    await change(c, 'alias:小张', role: 'participant');
    await rerun(c, '小张来了。', extraction('小张来了。', [], [[]]));
    final id = (await overrides(c)).single['id'];
    expect((await overrides(c)).single['remap_state'], 'needs_review');
    expect(await mentions(c), isEmpty);
    await db.customStatement("CREATE TRIGGER no_repeated_review BEFORE UPDATE OF remap_state ON card_person_overrides WHEN OLD.id='$id' AND OLD.remap_state='needs_review' BEGIN SELECT RAISE(ABORT, 'repeated review write'); END");
    await rebuild(c);
    expect(await mentions(c), isEmpty);
  });

  for (final addObject in [false, true]) {
    test(addObject ? '补人独立新建' : 'alias 同写法不同说明多个候选进入 review', () async {
      await addPerson('A'); await alias('A', '小张');
      final c = await simple();
      if (addObject) {
        await add(c, 'A', 'participant');
        expect((await overrides(c)).single['remap_state'], 'ok');
        expect((await mentions(c)).single['role'], 'participant');
      } else {
        await change(c, 'alias:小张', role: 'participant');
        await rerun(c, '小张来了。', extraction('小张来了。', [person('a', '小张', '同学'), person('b', '小张', '同事')], [[mention('a'), mention('b')]]));
        expect((await overrides(c)).single['remap_state'], 'needs_review');
        expect((await mentions(c)).single['role'], 'mentioned');
      }
      expect((await mentions(c)).single['person_id'], 'A');
    });
  }

  test('基线中多个写法已绑定同一人时先去重，C7 可正常改角色并保留全部位置', () async {
    await addPerson('P');
    await alias('P', '小张');
    await alias('P', '张哥');
    const text = '小张找张哥。';
    final c = await publish(text, extraction(text, [person('a', '小张'), person('b', '张哥')], [[mention('a'), mention('b')]]));
    await change(c, 'person:P', role: 'participant');
    expect((await mentions(c)).single['role'], 'participant');
    expect((await overrides(c)).map((o) => o['remap_state']).toSet(), {'ok'});
    expect(await s.q('SELECT span_start, span_end FROM (SELECT m0.id AS mention_id, j.value ->> 0 AS span_start, j.value ->> 1 AS span_end FROM card_people m0, json_each(m0.spans_json) j) ORDER BY span_start'), [{'span_start': 0, 'span_end': 2}, {'span_start': 3, 'span_end': 5}]);
  });

  test('mention_add 0 匹配创建 user 提及；锚点是事件范围，未伪造整段人名位置；可撤销', () async {
    await addPerson('P');
    final c = await publish('天气好。', extraction('天气好。', [], [[]]));
    final id = await add(c, 'P', 'participant');
    expect((await mentions(c)).single, allOf(containsPair('person_id', 'P'), containsPair('role', 'participant'), containsPair('source', 'user')));
    final o = (await overrides(c)).single;
    expect([o['target_kind'], o['target_signature'], o['operation'], o['anchor_start'], o['anchor_end']], ['mention_add', 'person:P', 'add', 0, 4]);
    expect(await s.q('SELECT * FROM (SELECT m0.id AS mention_id, j.value ->> 0 AS span_start, j.value ->> 1 AS span_end FROM card_people m0, json_each(m0.spans_json) j)'), isEmpty);
    await UndoCommands(s).undo(id);
    expect(await mentions(c), isEmpty);
  });

  test('mention_add 1 匹配与已有提及折叠，可撤销恢复角色、source 和全部位置', () async {
    await addPerson('P');
    await alias('P', '小张');
    final c = await simple(), before = await mentions(c);
    final id = await add(c, 'P', 'participant');
    expect(await mentions(c), hasLength(1));
    expect((await mentions(c)).single['role'], 'participant');
    expect((await mentions(c)).single['source'], 'user');
    expect(await s.q('SELECT span_start, span_end FROM (SELECT m0.id AS mention_id, j.value ->> 0 AS span_start, j.value ->> 1 AS span_end FROM card_people m0, json_each(m0.spans_json) j)'), [{'span_start': 0, 'span_end': 2}]);
    await UndoCommands(s).undo(id);
    expect(await mentions(c), before);
  });

  test('人工补人之后可继续改角色，及重复补同一人仍只产生一条提及', () async {
    await addPerson('P');
    final c = await publish('天气好。', extraction('天气好。', [], [[]]));
    await add(c, 'P', 'mentioned');
    await change(c, 'person:P', role: 'participant');
    expect((await mentions(c)).single['role'], 'participant');
    await add(c, 'P', 'mentioned');
    expect((await mentions(c)).single['role'], 'participant');
    expect((await overrides(c)).every((o) => o['remap_state'] == 'ok'), isTrue);
  });

  test('公开命令按 created_utc_ms、id 顺序折叠，不撤销的 needs_review 行不参与', () async {
    final c = await simple();
    await change(c, 'alias:小张', role: 'mentioned');
    final latest = await change(c, 'alias:小张', role: 'participant');
    expect((await mentions(c)).single['role'], 'participant');
    await s.x("UPDATE card_person_overrides SET remap_state='needs_review' WHERE origin_command_id=?", [latest]);
    await rebuild(c);
    expect((await mentions(c)).single['role'], 'mentioned');
  });

  test('探针场景：纠正→重识别保留→编辑后位置重映射仍生效→原写法消失 needs_review', () async {
    final c = await simple();
    await change(c, 'alias:小张', role: 'participant');
    await rerun(c, '小张来了。', extraction('小张来了。', [person('p', '小张')], [[mention('p')]]));
    expect((await mentions(c)).single['role'], 'participant');
    await rerun(c, '今天小张来了。', extraction('今天小张来了。', [person('p', '小张')], [[mention('p')]]), edit: true);
    final o = (await overrides(c)).single;
    expect([o['anchor_start'], o['anchor_end'], o['anchor_text'], o['remap_state']], [2, 4, '小张', 'remapped']);
    expect((await mentions(c)).single['role'], 'participant');
    await cards.editCard(c, '今天阳光很好。', expectedRevision: 2);
    expect((await overrides(c)).single['remap_state'], 'needs_review');
    fx.script.add((_) => (error: null, raw: extraction('今天阳光很好。', [], [[]])));
    expect(await runner.runNext(), RunResult.done);
    expect(await mentions(c), isEmpty);
  });

  for (final similar in [true, false]) {
    test('C7 整句搬动且位置映射失败时，前后文相似度${similar ? '≥ 0.6 重映射' : '< 0.6 needs_review'}', () async {
      const tail = '一二三四五六七八九十甲乙丙丁戊己庚辛。';
      const before = '今天和小张去看电影了。$tail';
      final after = similar ? '$tail今天和小张去看电影。' : '$tail明年再找小张聚聚吧。';
      final c = await publish(before, extraction(before, [person('p', '小张')], [[mention('p')], []]));
      await change(c, 'alias:小张', role: 'participant');
      expect(TextMapping(before, after).mapRange(before.indexOf('小张'), before.indexOf('小张') + 2), isNull);
      await rerun(c, after, extraction(after, [person('p', '小张')], [[], [mention('p')]]), edit: true);
      expect((await overrides(c)).single['remap_state'], similar ? 'remapped' : 'needs_review');
      expect((await mentions(c)).single['role'], similar ? 'participant' : 'mentioned');
    });
  }

  test('C8 事件锚点随编辑整体移动后在新事件继续生效，原事件文字被替换时 needs_review', () async {
    await addPerson('P');
    final c = await publish('天气好。', extraction('天气好。', [], [[]]));
    await add(c, 'P', 'participant');
    await rerun(c, '开场。天气好。', extraction('开场。天气好。', [], [[], []]), edit: true);
    expect((await mentions(c)).single['ordinal'], 1);
    expect((await mentions(c)).single['person_id'], 'P');
    expect([(await overrides(c)).single['anchor_start'], (await overrides(c)).single['remap_state']], [3, 'remapped']);
    await cards.editCard(c, '开场。下雨了。', expectedRevision: 2);
    expect((await overrides(c)).single['remap_state'], 'needs_review');
  });

  test('批量事件列表空、无此签名或混入其它卡事件时整笔拒绝，数据库不变', () async {
    const text = '小张来了。天气好。';
    final c = await publish(text, extraction(text, [person('p', '小张')], [[mention('p')], []]));
    final other = await simple(), all = await events(c), signature = 'alias:小张';
    for (final keys in [<String>[], [all[0]['event_key'] as String, all[1]['event_key'] as String],
      [all[0]['event_key'] as String, (await events(other)).single['event_key'] as String], ['absent']]) {
      await unchanged(() => change(c, signature, keys: keys, role: 'participant'), 'not_found');
    }
  });

  test('批量写第二条覆盖时 SQL 失败，日志与第一条覆盖也全部回滚', () async {
    const text = '小张来了。小张走了。';
    final c = await publish(text, extraction(text, [person('p', '小张')], [[mention('p')], [mention('p')]]));
    final keys = [for (final e in await events(c)) e['event_key'] as String];
    await db.customStatement("CREATE TRIGGER fail_second BEFORE INSERT ON card_person_overrides WHEN NEW.event_key='${keys[1]}' BEGIN SELECT RAISE(ABORT, 'second mention failed'); END");
    final before = await dump();
    await expectLater(change(c, 'alias:小张', keys: keys, role: 'participant'),
        throwsA(isA<SqliteException>().having((e) => e.message, 'message', contains('second mention failed'))));
    expect(await dump(), before);
  });

  test('拒绝参数、人物、卡片和版本错误，两个命令的全部拒绝路径不写数据库', () async {
    await addPerson('P');
    final c = await simple(), k = await card(c), e = (await events(c)).single;
    final key = e['event_key'] as String, run = k['current_run_id'] as String, signature = 'alias:小张';
    await unchanged(() => personCorrections(s).overrideMention('absent', [(eventKey: key, selector: signature)], role: 'participant', expectedRevision: 1, expectedRunId: run), 'not_found');
    await unchanged(() => personCorrections(s).overrideMention(c, [(eventKey: key, selector: signature)], role: 'participant', expectedRevision: 2, expectedRunId: run), 'stale');
    await unchanged(() => personCorrections(s).overrideMention(c, [(eventKey: key, selector: signature)], role: 'participant', expectedRevision: 1, expectedRunId: 'old'), 'stale');
    await unchanged(() => change(c, signature, personId: 'absent'), 'no_person');
    await unchanged(() => change(c, 'pending:absent', role: 'participant'), 'not_found');
    await unchanged(() => change(c, 'person:absent', role: 'participant'), 'not_found');
    await unchanged(() => change(c, 'bad', role: 'participant'), 'not_found');
    await unchanged(() => change(c, signature, role: 'invalid'), 'not_found');
    await unchanged(() => change(c, signature), 'not_found');
    await unchanged(() => change(c, signature, delete: true, role: 'participant'), 'not_found');
    await unchanged(() => add(c, 'absent', 'participant'), 'no_person');
    await unchanged(() => add(c, 'P', 'invalid'), 'not_found');
    await unchanged(() => personCorrections(s).addMention('absent', key, 'P', 'mentioned', expectedRevision: 1, expectedRunId: run), 'not_found');
    await unchanged(() => personCorrections(s).addMention(c, 'absent', 'P', 'mentioned', expectedRevision: 1, expectedRunId: run), 'not_found');
    await unchanged(() => personCorrections(s).addMention(c, key, 'P', 'mentioned', expectedRevision: 2, expectedRunId: run), 'stale');
    await unchanged(() => personCorrections(s).addMention(c, key, 'P', 'mentioned', expectedRevision: 1, expectedRunId: 'old'), 'stale');
    final other = await simple(), otherKey = (await events(other)).single['event_key'] as String;
    await unchanged(() => personCorrections(s).addMention(c, otherKey, 'P', 'mentioned', expectedRevision: 1, expectedRunId: run), 'not_found');
    await cards.deleteCard(c);
    await unchanged(() => change(c, signature, role: 'participant'), 'stale');
    await unchanged(() => add(c, 'P', 'mentioned'), 'stale');
  });
}
