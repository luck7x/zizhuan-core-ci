import 'dart:convert';
import 'dart:io';

import 'package:drift/native.dart';
import 'package:test/test.dart';
import 'package:timezone/data/latest.dart' as tzdata;
import 'package:zizhuan_core/cards/src/cards.dart';
import 'package:zizhuan_core/legacy/extraction/src/corrections/corrections.dart';
import 'package:zizhuan_core/legacy/extraction/src/corrections/undo.dart';
import 'package:zizhuan_core/base/src/clock.dart';
import 'package:zizhuan_core/infra/src/db/database.dart';
import 'package:zizhuan_core/legacy/extraction/src/pipeline/runner.dart';
import 'package:zizhuan_core/infra/src/db/store.dart';

import '../pipeline_test.dart' show FakeExtractor, fakeV3;
import 'package:zizhuan_core/infra/src/commands/command_log.dart';
import 'package:zizhuan_core/assembly/assembly.dart';
import '../../../support/convert_check.dart';

void main() {
  setUpAll(tzdata.initializeTimeZones);
  final schema = jsonDecode(File('../../../lab/model-contract/extract_v3.schema.json').readAsStringSync()) as Map;
  late AppDb db;
  late Store s;
  late CardCommands cards;
  late CorrectionCommands corrections;
  late FakeExtractor fx;
  late Runner runner;

  setUp(() {
    db = assembledDb(NativeDatabase.memory());
    var serial = 0;
    s = assembledStore(db, FakeClock(DateTime.utc(2026, 11, 16, 12).millisecondsSinceEpoch), newId: () => 'time${(++serial).toString().padLeft(5, '0')}');
    cards = cardCommands(s);
    corrections = CorrectionCommands(s);
    fx = FakeExtractor();
    runner = Runner(s, fx, schema);
  });
  tearDown(() => db.close());
  tearDown(() => checkPeopleConversion(s)); // 第 5 步对拍；后注册的先执行，在关库之前

  Future<String> publish([String text = '昨天吃饭。']) async {
    final c = await cards.writeCard(text);
    fx.script.add((t) => (error: null, raw: fakeV3(t, times: {0: '昨天'})));
    expect(await runner.runNext(), RunResult.done);
    return c;
  }
  Future<Row> card(String c) async => (await s.q('SELECT * FROM cards WHERE id=?', [c])).single;
  Future<Row> event(String c) async => (await s.q('SELECT * FROM events WHERE card_id=? ORDER BY ordinal LIMIT 1', [c])).single;
  Future<Row> value(String c) async => (await s.q('SELECT tense, occurs_status, occurs_source, occurs_precision, occurs_start_utc_ms, occurs_end_utc_ms, occurrence_date, planned_for_date, sort_utc_ms '
      'FROM events WHERE card_id=? ORDER BY ordinal LIMIT 1', [c])).single;
  Future<String> setTime(String c, EventTime time) async {
    final k = await card(c), e = await event(c);
    return corrections.overrideEventTime(c, e['event_key'] as String, time, expectedRevision: k['revision'] as int, expectedRunId: k['current_run_id'] as String);
  }
  Future<String> setTense(String c, String tense) async {
    final k = await card(c), e = await event(c);
    return corrections.overrideTense(c, e['event_key'] as String, tense, expectedRevision: k['revision'] as int, expectedRunId: k['current_run_id'] as String);
  }
  Future<void> reanalyze(String c, {String? text}) async {
    if (text == null) {
      await cards.reanalyze(c);
    } else {
      await cards.editCard(c, text, expectedRevision: (await card(c))['revision'] as int);
    }
    fx.script.add((t) => (error: null, raw: fakeV3(t, times: {0: '昨天'})));
    expect(await runner.runNext(), RunResult.done);
  }
  Future<String> dump() async {
    final tables = await s.q("SELECT name FROM sqlite_master WHERE type='table' AND name NOT LIKE 'sqlite_%' AND name NOT GLOB 'search_index*' AND name<>'search_dirty' ORDER BY name");
    return jsonEncode({for (final t in tables) t['name'] as String: await s.q('SELECT * FROM "${t['name']}" ORDER BY rowid')});
  }

  test('改发生时间写用户区间、输入地时区和归属日，同 revision 重新识别保留', () async {
    final c = await publish();
    final id = await setTime(c, (date: '2026-11-20', precision: 'hour', startMin: 120, endMin: null));
    final start = DateTime.utc(2026, 11, 19, 18).millisecondsSinceEpoch;
    final expected = {
      'tense': 'past', 'occurs_status': 'resolved', 'occurs_source': 'user', 'occurs_precision': 'hour',
      'occurs_start_utc_ms': start, 'occurs_end_utc_ms': start + 3600000, 'occurrence_date': '2026-11-19', 'planned_for_date': null, 'sort_utc_ms': start,
    };
    expect(await value(c), expected);
    final override = (await s.q('SELECT * FROM user_overrides WHERE origin_command_id=?', [id])).single;
    expect([override['anchor_start'], override['anchor_end'], override['anchor_text']], [0, 5, '昨天吃饭。']);
    expect(jsonDecode(override['value_json'] as String), {'date': '2026-11-20', 'precision': 'hour', 'start_min': 120, 'end_min': 180});
    expect((await s.q('SELECT kind FROM command_log WHERE id=?', [id])).single['kind'], 'overrideEventTime');
    await reanalyze(c);
    expect(await value(c), expected);
  });

  test('只改时态按已解析 AI 时间重算 planned_for_date，改回已发生时清空', () async {
    final c = await publish();
    await setTense(c, 'planned');
    expect(await value(c), allOf(containsPair('tense', 'planned'), containsPair('planned_for_date', '2026-11-15'), containsPair('occurs_source', 'rule')));
    await setTense(c, 'past');
    expect(await value(c), allOf(containsPair('tense', 'past'), containsPair('planned_for_date', null)));
  });

  test('编辑另一件事保留本事件覆盖，编辑本事件后 needs_review 并回到 AI 时间', () async {
    final c = await publish('昨天吃饭。散步。');
    final id = await setTime(c, (date: '2026-11-20', precision: 'day', startMin: null, endMin: null));
    await reanalyze(c, text: '昨天吃饭。慢慢散步。');
    expect(await value(c), allOf(containsPair('occurs_source', 'user'), containsPair('occurrence_date', '2026-11-20')));
    expect((await s.q('SELECT remap_state FROM user_overrides WHERE origin_command_id=?', [id])).single['remap_state'], 'remapped');
    await reanalyze(c, text: '昨天喝茶。慢慢散步。');
    expect((await s.q('SELECT remap_state FROM user_overrides WHERE origin_command_id=?', [id])).single['remap_state'], 'needs_review');
    expect(await value(c), allOf(containsPair('occurs_source', 'rule'), containsPair('occurrence_date', '2026-11-15')));
  });

  test('撤销时间回到 AI；resetEvent 恢复 AI 时间与时态，撤销 reset 还原用户结果', () async {
    final c = await publish(), ai = await value(c);
    final first = await setTime(c, (date: '2026-11-20', precision: 'minute', startMin: 600, endMin: null));
    await UndoCommands(s).undo(first);
    expect(await value(c), ai);
    await setTime(c, (date: '2026-11-20', precision: 'part_of_day', startMin: 1380, endMin: 1560));
    await setTense(c, 'planned');
    final user = await value(c);
    expect(user, allOf(containsPair('tense', 'planned'), containsPair('planned_for_date', '2026-11-20'),
        containsPair('occurs_end_utc_ms', DateTime.utc(2026, 11, 20, 18).millisecondsSinceEpoch)));
    final k = await card(c), e = await event(c);
    final reset = await corrections.resetEvent(c, e['event_key'] as String, expectedRevision: 1, expectedRunId: k['current_run_id'] as String);
    expect(await value(c), ai);
    expect((await s.q('SELECT kind FROM command_log WHERE id=?', [reset])).single['kind'], 'resetEvent');
    await UndoCommands(s).undo(reset);
    expect(await value(c), user);
  });

  test('revision/run/事件归属及非法值全部拒绝，数据库不变', () async {
    final c = await publish(), other = await publish(), e = await event(c), k = await card(c);
    final key = e['event_key'] as String, run = k['current_run_id'] as String, foreign = (await event(other))['event_key'] as String;
    const valid = (date: '2026-11-20', precision: 'day', startMin: null, endMin: null);
    final cases = <({String reason, Future<Object?> Function() action})>[
      (reason: 'stale', action: () => corrections.overrideEventTime(c, key, valid, expectedRevision: 2, expectedRunId: run)),
      (reason: 'stale', action: () => corrections.overrideTense(c, key, 'planned', expectedRevision: 1, expectedRunId: 'old')),
      (reason: 'not_found', action: () => corrections.resetEvent(c, foreign, expectedRevision: 1, expectedRunId: run)),
      (reason: 'invalid_value', action: () => setTime(c, (date: '2026-02-30', precision: 'day', startMin: null, endMin: null))),
      (reason: 'invalid_value', action: () => setTime(c, (date: '2026-11-20', precision: 'invalid', startMin: null, endMin: null))),
      (reason: 'invalid_value', action: () => setTime(c, (date: '2026-11-20', precision: 'minute', startMin: null, endMin: null))),
      (reason: 'invalid_value', action: () => setTime(c, (date: '2026-11-20', precision: 'hour', startMin: 60, endMin: 61))),
      (reason: 'invalid_value', action: () => setTime(c, (date: '2026-11-20', precision: 'part_of_day', startMin: 600, endMin: null))),
      (reason: 'invalid_value', action: () => setTime(c, (date: '2026-11-20', precision: 'part_of_day', startMin: 600, endMin: 500))),
      (reason: 'invalid_value', action: () => setTime(c, (date: '2026-11-20', precision: 'day', startMin: 600, endMin: null))),
      (reason: 'invalid_value', action: () => setTense(c, 'invalid')),
    ];
    for (final testCase in cases) {
      final before = await dump();
      await expectLater(testCase.action(), throwsA(isA<CommandRejected>().having((error) => error.reason, 'reason', testCase.reason)));
      expect(await dump(), before);
    }
  });
}
