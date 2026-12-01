import 'dart:convert';
import 'dart:io';

import 'package:drift/native.dart';
import 'package:test/test.dart';
import 'package:timezone/data/latest.dart' as tzdata;
import 'package:zizhuan_core/cards/src/cards.dart';
import 'package:zizhuan_core/infra/src/commands/command_log.dart';
import 'package:zizhuan_core/legacy/extraction/src/corrections/corrections.dart';
import 'package:zizhuan_core/people/src/commands/people.dart';
import 'package:zizhuan_core/legacy/extraction/src/corrections/undo.dart';
import 'package:zizhuan_core/base/src/clock.dart';
import 'package:zizhuan_core/infra/src/db/database.dart';
import 'package:zizhuan_core/people/src/domain/identity.dart';
import 'package:zizhuan_core/legacy/extraction/src/pipeline/runner.dart';
import 'package:zizhuan_core/infra/src/db/store.dart';
import 'package:zizhuan_core/legacy/extraction/src/projection/rebuild.dart';

import '../../../people/people_test.dart' show extraction, person, mention;
import '../pipeline_test.dart' show FakeExtractor;
import 'targets.dart';
import 'package:zizhuan_core/assembly/assembly.dart';
import '../../../support/convert_check.dart';

void main() {
  setUpAll(tzdata.initializeTimeZones);
  final schema = jsonDecode(File('../../../lab/model-contract/extract_v3.schema.json').readAsStringSync()) as Map;
  late AppDb db;
  late Store s;
  late FakeClock clock;
  late CardCommands cards;
  late CorrectionCommands corrections;
  late FakeExtractor fx;
  late Runner runner;

  setUp(() {
    db = assembledDb(NativeDatabase.memory());
    clock = FakeClock(DateTime.utc(2026, 11, 16, 12).millisecondsSinceEpoch);
    var serial = 0;
    s = assembledStore(db, clock, newId: () => 'r${(++serial).toString().padLeft(6, '0')}');
    cards = cardCommands(s);
    corrections = CorrectionCommands(s);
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
  Future<List<String>> keys(String c) async => [for (final e in await s.q('SELECT event_key FROM events WHERE card_id=? ORDER BY ordinal', [c])) e['event_key'] as String];
  Future<List<Row>> ms(String c) => s.q('SELECT e.ordinal, m.person_id, m.pending_key AS pending_person_key, m.role, m.surface, m.source FROM card_people m JOIN events e ON e.event_key=m.evidence_key '
      'WHERE e.card_id=? ORDER BY e.ordinal, m.surface, m.person_id', [c]);
  Future<List<Row>> ovs(String c) => s.q('SELECT * FROM card_person_overrides WHERE card_id=? ORDER BY created_utc_ms, id', [c]);
  Future<Row> pending(String c) async => (await s.q('SELECT * FROM pending_confirmations WHERE card_id=?', [c])).single;
  Future<void> addPerson(String id) => s.x('INSERT INTO people (id, display_name, palette_id, confirmed_utc_ms) VALUES (?, ?, 0, ?)', [id, '人物$id', s.now]);
  Future<void> alias(String id, String name) => s.x("INSERT INTO person_aliases (id, person_id, alias, alias_norm, source, created_utc_ms) VALUES (?, ?, ?, ?, 'user', ?)",
      [s.newId(), id, name, normalizePersonText(name), s.now]);
  Future<String> change(String c, String sig, {String? role, String? personId, bool delete = false, List<String>? events}) async {
    final k = await card(c);
    return personCorrections(s).overrideMention(c, await rowTargets(s, events ?? await keys(c), sig), role: role, personId: personId, delete: delete,
        expectedRevision: k['revision'] as int, expectedRunId: k['current_run_id'] as String);
  }
  Future<String> add(String c, String id, String role) async {
    final k = await card(c);
    return personCorrections(s).addMention(c, (await keys(c)).first, id, role, expectedRevision: k['revision'] as int, expectedRunId: k['current_run_id'] as String);
  }
  Future<String> reset(String c, String kind, String sig, {List<String>? events}) async {
    final k = await card(c);
    return personCorrections(s).resetOverrides(c, await rowTargets(s, events ?? await keys(c), sig),
        expectedRevision: k['revision'] as int, expectedRunId: k['current_run_id'] as String);
  }
  Future<List<({String kind, String key})>> preview(String c, String kind, String sig, {List<String>? events}) async =>
      personCorrections(s).previewReset(c, await rowTargets(s, events ?? await keys(c), sig));
  Future<void> rebuild(String c) => s.tx(() => rebuildProjection(s, c));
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

  for (final operation in ['role', 'person', 'delete', 'add']) {
    test('reset $operation：回到 AI 结果，重识别保持，撤销 reset 还原原修改', () async {
      await addPerson('P');
      await addPerson('Q');
      await alias('P', '小张');
      final text = operation == 'add' ? '天气好。' : '小张来了。';
      final raw = operation == 'add' ? extraction(text, [], [[]]) : extraction(text, [person('p', '小张')], [[mention('p')]]);
      final c = await publish(text, raw), ai = await ms(c);
      switch (operation) {
        case 'role': await change(c, 'person:P', role: 'participant');
        case 'person': await change(c, 'person:P', personId: 'Q');
        case 'delete': await change(c, 'person:P', delete: true);
        case 'add': await add(c, 'P', 'participant');
      }
      final corrected = await ms(c), old = (await ovs(c)).single;
      if (operation == 'delete') {
        await unchanged(() => preview(c, 'mention', 'alias:小张'), 'not_found');
        await unchanged(() => reset(c, 'mention', 'alias:小张'), 'not_found');
        await UndoCommands(s).undo(old['origin_command_id'] as String);
        expect(await ms(c), ai);
        return;
      }
      final sig = operation == 'person' ? 'person:Q' : 'person:P';
      final beforePreview = await dump();
      expect(await preview(c, operation == 'add' ? 'mention_add' : 'mention', sig), isEmpty);
      expect(await dump(), beforePreview);
      final id = await reset(c, operation == 'add' ? 'mention_add' : 'mention', sig);
      expect(await ms(c), ai);
      final rows = await ovs(c);
      expect(rows.first['revoked_by_command_id'], id);
      expect([rows.last['operation'], rows.last['value_json'], rows.last['origin_command_id']], ['reset', null, id]);
      await cards.reanalyze(c);
      fx.script.add((_) => (error: null, raw: raw));
      expect(await runner.runNext(), RunResult.done);
      expect(await ms(c), ai);
      await UndoCommands(s).undo(id);
      expect(await ms(c), corrected);
      expect((await s.q('SELECT * FROM card_person_overrides WHERE id=?', [old['id']])).single, old);
    });
  }

  test('NotAPerson 屏蔽对象仍保留定位，当前投影不可 reset；撤销原命令恢复', () async {
    final a = await simple(), b = await simple(), p = await pending(a);
    final result = await peopleCommands(s).confirmPerson(p['id'] as String, const NotAPerson(), generation: 1);
    expect((await ovs(a)).single['remap_state'], 'ok');
    await unchanged(() => preview(a, 'mention', 'alias:小张'), 'not_found');
    await unchanged(() => reset(a, 'mention', 'alias:小张'), 'not_found');
    await UndoCommands(s).undo(result.commandId);
    expect((await ms(a)).single['person_id'], isNull);
    expect((await ms(b)).single['person_id'], isNull);
    expect((await pending(a))['state'], 'open');
    expect((await pending(b))['state'], 'open');
  });

  test('reset 只撤回所选来源的活动别名、规则、关系；其它来源及已作废行不动', () async {
    await addPerson('P');
    await addPerson('Q');
    final a = await simple();
    final source = await change(a, 'alias:小张', role: 'participant');
    final journal = CommandJournal(s);
    await journal.insertOwned('person_aliases', source, {'id': 'alias', 'person_id': 'P', 'alias': '小张', 'alias_norm': '小张', 'source': 'user', 'created_utc_ms': s.now});
    await journal.insertOwned('rejection_rules', source, {'id': 'rule', 'kind': 'not_a_person', 'rule_key': '小李', 'rejected_utc_ms': s.now});
    await journal.insertOwned('user_relations', source, {'relation_key': 'relation', 'a_person_id': 'P', 'b_person_id': 'Q', 'kind': 'friend', 'directed': 0, 'state': 'active', 'created_utc_ms': s.now});
    await journal.insertOwned('person_aliases', source, {'id': 'oldAlias', 'person_id': 'P', 'alias': '老师', 'alias_norm': '老师', 'source': 'user', 'created_utc_ms': s.now, 'revoked_utc_ms': s.now});
    final otherSource = await s.tx(() => journal.record('unrelated'));
    await journal.insertOwned('person_aliases', otherSource, {'id': 'otherAlias', 'person_id': 'Q', 'alias': '小王', 'alias_norm': '小王', 'source': 'user', 'created_utc_ms': s.now});
    await rebuild(a);
    final b = await simple(); // 别名生效后发布，没有待确认，reset 也必须按当前观察重建。
    expect(await s.q('SELECT id FROM pending_confirmations WHERE card_id=?', [b]), isEmpty);
    final beforeOther = await s.q("SELECT * FROM person_aliases WHERE id IN ('oldAlias','otherAlias') ORDER BY id");
    final beforeEffects = [await s.q("SELECT * FROM person_aliases WHERE id='alias'"), await s.q('SELECT * FROM rejection_rules'), await s.q('SELECT * FROM user_relations')];
    expect(await preview(a, 'mention', 'person:P'), [(kind: 'not_a_person', key: '小李'), (kind: 'person_alias', key: '小张'), (kind: 'user_relation', key: 'relation')]);
    final id = await reset(a, 'mention', 'person:P');
    expect((await ms(b)).single['person_id'], isNull);
    expect((await pending(b))['state'], 'open');
    expect((await s.q("SELECT revoked_by_command_id FROM person_aliases WHERE id='alias'")).single['revoked_by_command_id'], id);
    expect((await s.q('SELECT state FROM user_relations')).single['state'], 'revoked');
    expect(await s.q("SELECT * FROM person_aliases WHERE id IN ('oldAlias','otherAlias') ORDER BY id"), beforeOther);
    await UndoCommands(s).undo(id);
    expect([await s.q("SELECT * FROM person_aliases WHERE id='alias'"), await s.q('SELECT * FROM rejection_rules'), await s.q('SELECT * FROM user_relations')], beforeEffects);
    expect((await ms(b)).single['person_id'], 'P');
  });

  test('同一目标先补人再改角色，reset 清除 mention_add 与 mention，撤销全部恢复', () async {
    await addPerson('P');
    final c = await publish('天气好。', extraction('天气好。', [], [[]]));
    await add(c, 'P', 'mentioned');
    await change(c, 'person:P', role: 'participant');
    final corrected = await ms(c), old = await ovs(c);
    final id = await reset(c, 'mention_add', 'person:P');
    expect(await ms(c), isEmpty);
    for (final row in old) {
      expect((await s.q('SELECT revoked_by_command_id FROM card_person_overrides WHERE id=?', [row['id']])).single['revoked_by_command_id'], id);
    }
    await UndoCommands(s).undo(id);
    expect(await ms(c), corrected);
  });

  test('pending 经 binding 归一后 reset 改角色；保留确认 binding 和原历史签名', () async {
    await addPerson('P');
    final c = await simple(), signature = 'alias:小张';
    final changed = await change(c, signature, role: 'participant');
    final p = await pending(c);
    final confirmation = await peopleCommands(s).confirmPerson(p['id'] as String, const ExistingPerson('P', remember: false), generation: 1);
    final binding = await s.q('SELECT * FROM card_person_overrides WHERE origin_command_id=?', [confirmation.commandId]);
    await reset(c, 'mention', 'person:P');
    expect((await ms(c)).single['person_id'], 'P');
    expect((await ms(c)).single['role'], 'mentioned');
    expect(await s.q('SELECT * FROM card_person_overrides WHERE origin_command_id=?', [confirmation.commandId]), binding);
    expect((await s.q('SELECT target_signature FROM card_person_overrides WHERE origin_command_id=?', [changed])).single['target_signature'], signature);
  });

  test('人物合并后 reset 针对旧人物的覆盖，用新人物签名可找到同一目标', () async {
    await addPerson('A'); await addPerson('B'); await alias('A', '小张');
    final c = await simple();
    await change(c, 'person:A', role: 'participant');
    await s.x("UPDATE people SET merged_into='B' WHERE id='A'");
    await rebuild(c);
    await reset(c, 'mention', 'person:B');
    expect((await ms(c)).single['person_id'], 'B');
    expect((await ms(c)).single['role'], 'mentioned');
  });

  for (final adding in [false, true]) {
    test('reset 后又${adding ? '补人' : '改角色'}：撤销 reset 报 later_changes，includeLater 完整恢复', () async {
      await addPerson('P');
      final c = adding ? await publish('天气好。', extraction('天气好。', [], [[]])) : await simple();
      final signature = adding ? 'person:P' : 'alias:小张';
      if (adding) { await add(c, 'P', 'mentioned'); } else { await change(c, signature, role: 'participant'); }
      final corrected = await ms(c);
      final resetId = await reset(c, adding ? 'mention_add' : 'mention', signature);
      final later = adding ? await add(c, 'P', 'participant') : await change(c, signature, role: 'mentioned');
      if (adding) {
        final undoId = await UndoCommands(s).undo(resetId);
        final args = jsonDecode((await s.q('SELECT args_json FROM command_log WHERE id=?', [undoId])).single['args_json'] as String) as Map;
        expect(args['commandIds'], [resetId]); // 再补同人是新 add 对象，不修改已 reset 的旧对象。
        expect((await ms(c)).single['role'], 'participant');
        expect((await ovs(c)).singleWhere((o) => o['origin_command_id'] == later)['revoked_utc_ms'], isNull);
        return;
      }
      await unchanged(() => UndoCommands(s).undo(resetId), 'later_changes');
      final undoId = await UndoCommands(s).undo(resetId, includeLater: true);
      final args = jsonDecode((await s.q('SELECT args_json FROM command_log WHERE id=?', [undoId])).single['args_json'] as String) as Map;
      expect(args['commandIds'], [later, resetId]);
      expect(await ms(c), corrected);
    });
  }

  test('另一个人物被补入时不误作废当前目标 reset，也不阻止撤销 reset', () async {
    await addPerson('Q');
    final c = await simple(), signature = 'alias:小张';
    await change(c, signature, role: 'participant');
    final id = await reset(c, 'mention', signature);
    await add(c, 'Q', 'mentioned');
    final marker = (await s.q('SELECT * FROM card_person_overrides WHERE origin_command_id=?', [id])).single;
    expect(marker['revoked_utc_ms'], isNull);
    await UndoCommands(s).undo(id);
    expect((await ms(c)).singleWhere((m) => m['surface'] == '小张')['role'], 'participant');
    expect((await ms(c)).singleWhere((m) => m['person_id'] == 'Q')['role'], 'mentioned');
  });

  test('批量 reset：一条日志、每事件一条 marker，一次撤销恢复两个事件', () async {
    const text = '小张来了。小张走了。';
    final c = await publish(text, extraction(text, [person('p', '小张')], [[mention('p')], [mention('p')]]));
    final sig = 'alias:小张';
    await change(c, sig, role: 'participant');
    final corrected = await ms(c);
    final id = await reset(c, 'mention', sig);
    expect((await ms(c)).map((m) => m['role']), ['mentioned', 'mentioned']);
    expect(await s.q('SELECT id FROM card_person_overrides WHERE origin_command_id=?', [id]), hasLength(2));
    expect((await s.q('SELECT kind FROM command_log WHERE id=?', [id])).single['kind'], 'resetOverrides');
    await UndoCommands(s).undo(id);
    expect(await ms(c), corrected);
  });

  test('批量 reset 写第二个 marker 失败时，覆盖、日志和投影整笔回滚', () async {
    const text = '小张来了。小张走了。';
    final c = await publish(text, extraction(text, [person('p', '小张')], [[mention('p')], [mention('p')]]));
    final sig = 'alias:小张';
    await change(c, sig, role: 'participant');
    final second = (await keys(c)).last;
    await db.customStatement("CREATE TRIGGER fail_reset BEFORE INSERT ON card_person_overrides WHEN NEW.operation='reset' AND NEW.event_key='$second' BEGIN SELECT RAISE(ABORT, 'reset failed'); END");
    final before = await dump();
    await expectLater(reset(c, 'mention', sig), throwsA(isA<SqliteException>().having((e) => e.message, 'message', contains('reset failed'))));
    expect(await dump(), before);
  });

  test('两条 needs_review 覆盖一次丢弃、一条日志，一次撤销恢复全部', () async {
    const text = '小张来了。小张走了。';
    final c = await publish(text, extraction(text, [person('p', '小张')], [[mention('p')], [mention('p')]]));
    await change(c, 'alias:小张', role: 'participant');
    await s.x("UPDATE card_person_overrides SET remap_state='needs_review' WHERE card_id=?", [c]);
    await rebuild(c);
    final before = await ovs(c), ids = [for (final o in before) o['id'] as String];
    final id = await corrections.discardOverride(c, ids);
    expect(await s.q("SELECT id FROM card_person_overrides WHERE card_id=? AND revoked_utc_ms IS NULL AND remap_state='needs_review'", [c]), isEmpty);
    for (final o in await ovs(c)) { expect(o['revoked_by_command_id'], id); }
    expect((await s.q('SELECT kind FROM command_log WHERE id=?', [id])).single['kind'], 'discardOverride');
    await UndoCommands(s).undo(id);
    expect(await ovs(c), before);
  });

  test('orphaned 可批量丢弃；只作废指定行，不连带同来源的规则或别名', () async {
    final c = await simple();
    final source = await change(c, 'alias:小张', role: 'participant');
    await s.x("UPDATE card_person_overrides SET remap_state='orphaned' WHERE card_id=?", [c]);
    await CommandJournal(s).insertOwned('rejection_rules', source, {'id': 'side', 'kind': 'not_a_person', 'rule_key': '其它', 'rejected_utc_ms': s.now});
    final before = await s.q('SELECT * FROM rejection_rules'), row = (await ovs(c)).single;
    final id = await corrections.discardOverride(c, [row['id'] as String]);
    expect(await s.q('SELECT * FROM rejection_rules'), before);
    await UndoCommands(s).undo(id);
    expect((await ovs(c)).single, row);
  });

  test('丢弃已编辑但尚未发布卡上的 needs_review 覆盖，不要求当前投影可编辑', () async {
    final c = await simple();
    await change(c, 'alias:小张', role: 'participant');
    await cards.editCard(c, '天气好。', expectedRevision: 1);
    final o = (await ovs(c)).single;
    expect(o['remap_state'], 'needs_review');
    final id = await corrections.discardOverride(c, [o['id'] as String]);
    expect((await ovs(c)).single['revoked_by_command_id'], id);
  });

  test('批量丢弃为空、含不存在/外卡/已作废行时，全部拒绝且数据库不变', () async {
    final a = await simple(), b = await simple();
    await change(a, 'alias:小张', role: 'participant');
    await change(b, 'alias:小张', role: 'participant');
    final aid = (await ovs(a)).single['id'] as String, bid = (await ovs(b)).single['id'] as String;
    await unchanged(() => corrections.discardOverride(a, []), 'not_found');
    await unchanged(() => corrections.discardOverride(a, [aid, 'missing']), 'stale');
    await unchanged(() => corrections.discardOverride(a, [aid, bid]), 'stale');
    await corrections.discardOverride(a, [aid]);
    await unchanged(() => corrections.discardOverride(a, [aid]), 'stale');
    await unchanged(() => corrections.discardOverride('missing', [bid]), 'stale');
    await cards.deleteCard(b);
    await unchanged(() => corrections.discardOverride(b, [bid]), 'stale');
  });

  test('批量丢弃第二条 SQL 失败时，第一条标记与日志也回滚', () async {
    const text = '小张来了。小张走了。';
    final c = await publish(text, extraction(text, [person('p', '小张')], [[mention('p')], [mention('p')]]));
    await change(c, 'alias:小张', role: 'participant');
    final ids = [for (final o in await ovs(c)) o['id'] as String];
    await db.customStatement("CREATE TRIGGER fail_discard BEFORE UPDATE OF revoked_utc_ms ON card_person_overrides WHEN OLD.id='${ids[1]}' BEGIN SELECT RAISE(ABORT, 'discard failed'); END");
    final before = await dump();
    await expectLater(corrections.discardOverride(c, ids), throwsA(isA<SqliteException>().having((e) => e.message, 'message', contains('discard failed'))));
    expect(await dump(), before);
  });

  test('preview 不更新临时 needs_review，reset 拒绝路径也完全不写库', () async {
    const text = '小张来了。天气好。';
    final c = await publish(text, extraction(text, [person('p', '小张')], [[mention('p')], []]));
    final sig = 'alias:小张', events = await keys(c), k = await card(c);
    await change(c, sig, events: [events.first], role: 'participant');
    // 人工层的行必须有锚点（v7）：用第一件事的范围，定位到的段与原来按事件键找到的相同
    await s.x("INSERT INTO card_person_overrides (id, card_id, base_revision, target_kind, event_key, anchor_start, anchor_end, anchor_text, anchor_before, anchor_after, target_signature, operation, value_json, created_utc_ms) "
        "VALUES ('unmatched', ?, 1, 'mention', ?, 0, 5, '小张来了。', '', '天气好。', 'pending:missing', 'set', '{\"role\":\"participant\"}', ?)", [c, events.first, s.now]);
    final before = await dump();
    expect(await preview(c, 'mention', sig, events: [events.first]), isEmpty);
    expect(await dump(), before);
    await unchanged(() => personCorrections(s).resetOverrides(c, [(eventKey: events.first, selector: 'invalid')], expectedRevision: 1, expectedRunId: k['current_run_id'] as String), 'not_found');
    await unchanged(() => personCorrections(s).resetOverrides(c, [], expectedRevision: 1, expectedRunId: k['current_run_id'] as String), 'not_found');
    await unchanged(() => personCorrections(s).resetOverrides(c, [(eventKey: events.first, selector: '')], expectedRevision: 1, expectedRunId: k['current_run_id'] as String), 'not_found');
    await unchanged(() => reset(c, 'mention', sig, events: events), 'not_found');
    await unchanged(() => reset(c, 'mention', 'pending:missing'), 'not_found');
    await unchanged(() => personCorrections(s).resetOverrides(c, [(eventKey: events.first, selector: sig)], expectedRevision: 2, expectedRunId: k['current_run_id'] as String), 'stale');
    await unchanged(() => personCorrections(s).resetOverrides(c, [(eventKey: events.first, selector: sig)], expectedRevision: 1, expectedRunId: 'old'), 'stale');
    await unchanged(() => personCorrections(s).previewReset('missing', [(eventKey: events.first, selector: sig)]), 'not_found');
    await unchanged(() => personCorrections(s).previewReset(c, [for (final e in events) (eventKey: e, selector: sig)]), 'not_found');
    await cards.deleteCard(c);
    await unchanged(() => reset(c, 'mention', sig), 'stale');
    await unchanged(() => preview(c, 'mention', sig), 'stale');
  });

  for (final stillPresent in [true, false]) {
    test('第 8 轮：旧轮次重建的 gen2 open 在新轮次发布时${stillPresent ? '同 ID 更新 payload' : '同 ID 过期'}', () async {
      const text = '开场。小张来了。';
      final c = await publish(text, extraction(text, [person('p', '小张')], [[], [mention('p')]]));
      final original = await pending(c);
      await cards.reanalyze(c);
      await rebuild(c);
      final reopened = await pending(c);
      expect([reopened['id'], reopened['state'], reopened['generation']], [original['id'], 'open', 2]);
      expect((await s.q('SELECT generation FROM analysis_runs WHERE id=(SELECT current_run_id FROM cards WHERE id=?)', [c])).single['generation'], 1);
      final raw = extraction(text, stillPresent ? [person('p', '小张')] : [], [[], stillPresent ? [mention('p')] : []]);
      if (stillPresent) {
        raw['segments'] = [{'text': text}];
        raw['events'] = [{...((raw['events'] as List)[1] as Map), 'segment': 0}];
      }
      clock.advance(const Duration(seconds: 5));
      fx.script.add((_) => (error: null, raw: raw));
      expect(await runner.runNext(), RunResult.done);
      final updated = await pending(c);
      expect([updated['id'], updated['created_utc_ms'], updated['generation']], [original['id'], original['created_utc_ms'], 2]);
      if (stillPresent) {
        expect(updated['state'], 'open');
        expect(updated['resolved_utc_ms'], isNull);
        expect((jsonDecode(updated['payload_json'] as String) as Map)['segment_text'], text);
        expect(updated['payload_json'], isNot(reopened['payload_json']));
      } else {
        expect([updated['state'], updated['resolved_utc_ms']], ['expired', s.now]);
        expect(await ms(c), isEmpty);
      }
    });
  }

  for (final table in ['person_aliases', 'rejection_rules']) {
    test('第 10 轮：$table 同命令内新建又作废不与后来同键新行构成依赖', () async {
      await addPerson('P');
      final c = await simple(), journal = CommandJournal(s);
      final x = await s.tx(() async {
        final id = await journal.record('selfRevoke', cardId: c, expectedRevision: 1);
        await journal.insertOwned(table, id, table == 'person_aliases'
            ? {'id': 'old', 'person_id': 'P', 'alias': '其它', 'alias_norm': '其它', 'source': 'user', 'created_utc_ms': s.now}
            : {'id': 'old', 'kind': 'not_a_person', 'rule_key': '其它', 'rejected_utc_ms': s.now});
        await journal.revoke(table, 'old', id);
        return id;
      });
      final y = await s.tx(() async {
        final id = await journal.record('later', cardId: c, expectedRevision: 1);
        await journal.insertOwned(table, id, table == 'person_aliases'
            ? {'id': 'new', 'person_id': 'P', 'alias': '其它', 'alias_norm': '其它', 'source': 'user', 'created_utc_ms': s.now}
            : {'id': 'new', 'kind': 'not_a_person', 'rule_key': '其它', 'rejected_utc_ms': s.now});
        return id;
      });
      final newRow = await s.q("SELECT * FROM $table WHERE id='new'");
      final undoId = await UndoCommands(s).undo(x);
      final args = jsonDecode((await s.q('SELECT args_json FROM command_log WHERE id=?', [undoId])).single['args_json'] as String) as Map;
      expect(args['commandIds'], [x]);
      expect(await s.q("SELECT * FROM $table WHERE id='new'"), newRow);
      expect((await s.q("SELECT revoked_by_command_id FROM $table WHERE id='old'")).single['revoked_by_command_id'], undoId);
      expect((await s.q('SELECT undone_utc_ms FROM command_log WHERE id=?', [y])).single['undone_utc_ms'], isNull);
    });
  }
}
