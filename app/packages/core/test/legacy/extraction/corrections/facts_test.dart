import 'dart:convert';
import 'dart:io';

import 'package:drift/native.dart';
import 'package:test/test.dart';
import 'package:timezone/data/latest.dart' as tzdata;
import 'package:zizhuan_core/legacy/extraction/src/ai/extract_v3_assets.dart';
import 'package:zizhuan_core/cards/src/cards.dart';
import 'package:zizhuan_core/legacy/extraction/src/corrections/corrections.dart';
import 'package:zizhuan_core/people/src/commands/people.dart';
import 'package:zizhuan_core/legacy/extraction/src/corrections/undo.dart';
import 'package:zizhuan_core/base/src/clock.dart';
import 'package:zizhuan_core/base/src/ids.dart';
import 'package:zizhuan_core/infra/src/db/database.dart';
import 'package:zizhuan_core/people/src/domain/identity.dart';
import 'package:zizhuan_core/legacy/extraction/src/pipeline/runner.dart';
import 'package:zizhuan_core/infra/src/db/store.dart';

import '../pipeline_test.dart' show FakeExtractor;
import 'package:zizhuan_core/infra/src/commands/command_log.dart';
import 'package:zizhuan_core/assembly/assembly.dart';
import '../../../support/convert_check.dart';

Map _person(String ref, String alias) => {'ref': ref, 'surface': alias, 'descriptor': ''};
Map _when(String surface, String target) => {'surface': surface, 'occurrence': 1, 'role': 'when', 'target': target};
Map _extraction(String text, List<Map> people, {List<Map> times = const [], List<Map> milestones = const [], List<Map> relations = const []}) => {
  'segments': [{'text': text}], 'people': people,
  'events': [{'segment': 0, 'summary': '听说大家的近况', 'tense': 'past', 'self_project_hint': 'none',
    'mentions': [for (final p in people) {'person': p['ref'], 'role': 'mentioned'}], 'time_mentions': times}],
  'milestones': milestones, 'relations': relations,
};

void main() {
  setUpAll(tzdata.initializeTimeZones);
  final examples = {for (final c in (jsonDecode(File('../../../lab/model-contract/cards.json').readAsStringSync()) as List).cast<Map>()) c['id']: c};
  final c9 = examples['c9']!, c13 = examples['c13']!;
  Map raw9([String? text]) => _extraction(text ?? c9['text'] as String, [_person('p1', '小张'), _person('p2', '小李')],
    times: [_when('周三', 'm1'), _when('周五', 'm2')], milestones: [
      {'ref': 'm1', 'persons': ['p1'], 'title': '面试', 'segment': 0},
      {'ref': 'm2', 'persons': ['p2'], 'title': '签约', 'segment': 0},
    ]);
  Map raw13() => _extraction(c13['text'] as String, [_person('p1', '表哥'), _person('p2', '表嫂'), _person('p3', '老周')],
    times: [_when('下个月', 'm1')], milestones: [{'ref': 'm1', 'persons': ['p1', 'p2'], 'title': '办婚礼', 'segment': 0}], relations: [
      {'a': 'p2', 'b': 'p1', 'kind': 'family', 'basis': 'explicit', 'period': 'current', 'segment': 0},
      {'a': 'p3', 'b': 'p1', 'kind': 'colleague', 'basis': 'explicit', 'period': 'past', 'segment': 0},
    ]);
  late AppDb db;
  late Store s;
  late CardCommands cards;
  late CorrectionCommands corrections;
  late FakeExtractor fx;
  late Runner runner;
  setUp(() {
    db = assembledDb(NativeDatabase.memory());
    s = assembledStore(db, FakeClock(DateTime.utc(2026, 11, 18, 12).millisecondsSinceEpoch), newId: sequentialIds('fact'));
    cards = cardCommands(s);
    corrections = CorrectionCommands(s);
    fx = FakeExtractor();
    runner = Runner(s, fx, extractV3Schema);
  });
  tearDown(() => db.close());
  tearDown(() => checkPeopleConversion(s)); // 第 5 步对拍；后注册的先执行，在关库之前

  Future<String> publish(Map raw, {String? input, RunResult result = RunResult.done}) async {
    final text = ((raw['segments'] as List).single as Map)['text'] as String;
    final card = await cards.writeCard(text, inputUtcMs: input == null ? null : DateTime.parse(input).millisecondsSinceEpoch);
    fx.script.add((_) => (error: null, raw: raw));
    expect(await runner.runNext(), result);
    return card;
  }
  Future<void> run(String card, Map raw, {bool reanalyze = true}) async {
    if (reanalyze) await cards.reanalyze(card);
    fx.script.add((_) => (error: null, raw: raw));
    expect(await runner.runNext(), RunResult.done);
  }
  Future<String> confirm(String card, String alias) async {
    final pending = (await s.q("SELECT * FROM pending_confirmations WHERE card_id=? AND state='open'", [card]))
        .singleWhere((p) => (jsonDecode(p['payload_json'] as String) as Map)['alias'] == alias);
    return (await peopleCommands(s).confirmPerson(pending['id'] as String, const NewPerson(), generation: pending['generation'] as int)).personId!;
  }
  Future<List<Row>> milestones(String card) => s.q('SELECT m.* FROM milestones m JOIN fact_identities f ON f.fact_key=m.fact_key WHERE f.card_id=? ORDER BY m.title', [card]);
  Future<List<Row>> identities(String card) => s.q('SELECT * FROM fact_identities WHERE card_id=? ORDER BY fact_key', [card]);
  Matcher stale() => throwsA(isA<CommandRejected>().having((e) => e.reason, 'reason', 'stale'));

  test('c9：两条大事分别读自己的 when，待确认当事人确认后变为 person_id', () async {
    final card = await publish(raw9(), input: c9['input'] as String), facts = await milestones(card);
    expect(facts, hasLength(2));
    final event = (await s.q('SELECT * FROM events WHERE card_id=?', [card])).single;
    final times = (jsonDecode((await s.q("SELECT payload_json FROM run_outputs WHERE run_id=? AND stage='time'", [event['source_run_id']])).single['payload_json'] as String) as Map)['events'] as List;
    final mentions = ((times.single as Map)['mentions'] as List).cast<Map>();
    for (final (title, ref, alias) in [('面试', 'm1', '小张'), ('签约', 'm2', '小李')]) {
      final fact = facts.singleWhere((m) => m['title'] == title), t = mentions.singleWhere((t) => t['target'] == ref);
      expect(fact, allOf(containsPair('source_event_key', event['event_key']), containsPair('status', 'candidate'),
          containsPair('at_start_utc_ms', t['start_utc_ms']), containsPair('at_end_utc_ms', t['end_utc_ms']),
          containsPair('at_precision', 'day'), containsPair('at_status', 'resolved')));
      expect(t['start_utc_ms'], isNotNull);
      expect((await s.q('SELECT * FROM milestone_people WHERE fact_key=?', [fact['fact_key']])).single,
          {'fact_key': fact['fact_key'], 'person_id': null, 'pending_person_key': pendingPersonKey(card, alias, '')});
      final person = await confirm(card, alias);
      expect((await s.q('SELECT * FROM milestone_people WHERE fact_key=?', [fact['fact_key']])).single,
          {'fact_key': fact['fact_key'], 'person_id': person, 'pending_person_key': null});
    }
    expect(facts[0]['at_start_utc_ms'], isNot(facts[1]['at_start_utc_ms']));
    expect(await s.q("SELECT * FROM temporal_mentions WHERE target='milestone'"), hasLength(2));
  });

  test('c13：未确认不投影关系，三人确认后 family 无向、past colleague explicit，婚礼由两人共有', () async {
    final raw = raw13();
    (raw['relations'] as List).add({'a': 'missing', 'b': 'p1', 'kind': 'friend', 'basis': 'inferred', 'period': 'unknown', 'segment': 0});
    final card = await publish(raw, input: c13['input'] as String);
    expect(await s.q('SELECT * FROM relations'), isEmpty);
    final a = await confirm(card, '表哥');
    expect(await s.q('SELECT * FROM relations'), isEmpty);
    final b = await confirm(card, '表嫂'), c = await confirm(card, '老周');
    final relations = await s.q('SELECT * FROM relations');
    expect(relations, hasLength(2));
    final family = relations.singleWhere((r) => r['kind'] == 'family'), pair = [a, b]..sort();
    expect(family, allOf(containsPair('a_person_id', pair[0]), containsPair('b_person_id', pair[1]), containsPair('directed', 0)));
    final colleagues = relations.singleWhere((r) => r['kind'] == 'colleague');
    expect({colleagues['a_person_id'], colleagues['b_person_id']}, {a, c});
    expect(colleagues, allOf(containsPair('period', 'past'), containsPair('basis', 'explicit'), containsPair('directed', 0)));
    final wedding = (await milestones(card)).single;
    expect((await s.q('SELECT person_id, pending_person_key FROM milestone_people WHERE fact_key=?', [wedding['fact_key']])).toSet(),
        hasLength(2));
    expect((await s.q('SELECT person_id FROM milestone_people WHERE fact_key=?', [wedding['fact_key']])).map((p) => p['person_id']).toSet(), {a, b});
    expect((await s.q('SELECT * FROM milestone_people')).every((p) => p['pending_person_key'] == null), isTrue);
    final output = (await s.q("SELECT payload_json, dropped_items_json FROM run_outputs WHERE stage='extract'")).single;
    expect(((jsonDecode(output['payload_json'] as String) as Map)['relations'] as List), hasLength(2));
    expect(jsonDecode(output['dropped_items_json'] as String), isNotEmpty);
  });

  test('重新识别事实键不变，编辑后消失的事实 retired，再次出现复用原键变 active', () async {
    final card = await publish(raw9()), before = await identities(card);
    await run(card, raw9());
    expect(await identities(card), before);
    const changed = '听说小张周三面试，大家都挺顺的。';
    await cards.editCard(card, changed, expectedRevision: 1);
    final one = _extraction(changed, [_person('p1', '小张')], times: [_when('周三', 'm1')],
        milestones: [{'ref': 'm1', 'persons': ['p1'], 'title': '面试', 'segment': 0}]);
    await run(card, one, reanalyze: false);
    expect(await identities(card), [for (final f in before) {...f, 'state': (f['signature'] as String).contains('签约') ? 'retired' : 'active'}]);
    final retired = (await identities(card)).singleWhere((f) => f['state'] == 'retired');
    await expectLater(corrections.deleteMilestone(retired['fact_key'] as String), stale());
    await cards.editCard(card, c9['text'] as String, expectedRevision: 2);
    await run(card, raw9(), reanalyze: false);
    expect(await identities(card), before);
  });

  test('删除大事写覆盖和永久拒绝，重新识别仍不出现，撤销恢复同一事实', () async {
    final card = await publish(raw9()), before = await milestones(card), fact = before.singleWhere((m) => m['title'] == '面试');
    await expectLater(corrections.deleteMilestone('missing'), stale());
    final command = await corrections.deleteMilestone(fact['fact_key'] as String);
    expect((await milestones(card)).map((m) => m['title']), ['签约']);
    expect((await s.q('SELECT * FROM user_overrides WHERE origin_command_id=?', [command])).single,
        allOf(containsPair('target_kind', 'milestone'), containsPair('fact_key', fact['fact_key']), containsPair('operation', 'delete')));
    expect((await s.q('SELECT * FROM rejection_rules WHERE origin_command_id=?', [command])).single['kind'], 'milestone');
    await run(card, raw9());
    expect((await milestones(card)).map((m) => m['title']), ['签约']);
    final undo = await UndoCommands(s).undo(command);
    expect(await milestones(card), before);
    expect((await s.q('SELECT revoked_by_command_id FROM rejection_rules WHERE origin_command_id=?', [command])).single['revoked_by_command_id'], undo);
  });

  test('同当事人同标题的两次大事按 when 排序编号，模型调换数组顺序不会交换删除对象', () async {
    const text = '听说小张去年面试，今年又面试。';
    Map raw({bool reverse = false}) {
      final facts = [
        {'ref': 'm2', 'persons': ['p1'], 'title': '面试', 'segment': 0},
        {'ref': 'm1', 'persons': ['p1'], 'title': '面试', 'segment': 0},
      ];
      return _extraction(text, [_person('p1', '小张')], times: [_when('去年', 'm1'), _when('今年', 'm2')],
          milestones: reverse ? facts.reversed.toList() : facts);
    }
    final card = await publish(raw());
    final before = (await milestones(card))..sort((a, b) => (a['at_start_utc_ms'] as int).compareTo(b['at_start_utc_ms'] as int));
    expect(before, hasLength(2));
    final earlier = before.first, later = before.last, stable = await identities(card);
    expect(earlier['at_start_utc_ms'], lessThan(later['at_start_utc_ms'] as int));
    expect(stable.singleWhere((f) => f['fact_key'] == earlier['fact_key'])['signature'], endsWith('|1'));
    expect(stable.singleWhere((f) => f['fact_key'] == later['fact_key'])['signature'], endsWith('|2'));
    final command = await corrections.deleteMilestone(earlier['fact_key'] as String);
    final rule = (await s.q('SELECT * FROM rejection_rules WHERE origin_command_id=?', [command])).single;
    expect(await milestones(card), [later]);
    await run(card, raw(reverse: true));
    expect(await milestones(card), [later], reason: '被删的去年面试保持隐藏，今年面试仍对应原 fact_key 和时间');
    expect(await identities(card), stable);
    expect((await s.q('SELECT * FROM rejection_rules WHERE origin_command_id=?', [command])).single, rule);
  });

  test('删除大事后编辑切成新段：来源事件变化仍复用事实与拒绝键，撤销后在当前事件恢复', () async {
    const original = '小张下个月办婚礼。我今天在图书馆整理笔记，把借来的书也按时还了，回去路上顺手买了水果。';
    final card = await publish(_extraction(original, [_person('p1', '小张')], times: [_when('下个月', 'm1')],
        milestones: [{'ref': 'm1', 'persons': ['p1'], 'title': '办婚礼', 'segment': 0}]));
    final fact = (await milestones(card)).single, stable = await identities(card);
    final command = await corrections.deleteMilestone(fact['fact_key'] as String);
    final rule = (await s.q('SELECT * FROM rejection_rules WHERE origin_command_id=?', [command])).single;
    const segments = ['听说小张下个月办婚礼。', '我今天在图书馆整理笔记，把借来的书也按时还了，', '回去路上顺手买了水果。'];
    final edited = segments.join();
    await cards.editCard(card, edited, expectedRevision: 1);
    final raw = _extraction(edited, [_person('p1', '小张')], times: [_when('下个月', 'm1')],
        milestones: [{'ref': 'm1', 'persons': ['p1'], 'title': '办婚礼', 'segment': 0}]);
    final event = ((raw['events'] as List).single as Map);
    raw['segments'] = [for (final text in segments) {'text': text}];
    raw['events'] = [
      event,
      for (var i = 1; i < segments.length; i++) {...event, 'segment': i, 'mentions': [], 'time_mentions': []},
    ];
    await run(card, raw, reanalyze: false);
    final current = (await s.q('SELECT * FROM events WHERE card_id=? AND ordinal=0', [card])).single;
    expect(current['event_key'], isNot(fact['source_event_key']), reason: '回归场景确实换了来源 event_key');
    expect(current['source_revision'], 2);
    expect(await milestones(card), isEmpty);
    expect(await identities(card), stable, reason: '复用 fact_key 与创建时签名，不新增事实身份');
    expect((await s.q('SELECT * FROM rejection_rules WHERE origin_command_id=?', [command])).single, rule);
    await UndoCommands(s).undo(command);
    expect((await milestones(card)).single, {...fact, 'source_event_key': current['event_key']});
    expect(await identities(card), stable);
    expect((await s.q("SELECT * FROM temporal_mentions WHERE event_key=? AND target='milestone'", [current['event_key']])).single['milestone_fact_key'], fact['fact_key']);
  });

  test('否定关系跨卡生效，重跑仍被屏蔽，撤销重建所有同签名的卡', () async {
    Map raw(String text) => _extraction(text, [_person('p1', '小张'), _person('p2', '小李')], relations: [
      {'a': 'p2', 'b': 'p1', 'kind': 'colleague', 'basis': 'explicit', 'period': 'past', 'segment': 0},
    ]);
    const textA = '小张和小李以前是同事。', textB = '听说小张和小李以前是同事。';
    final a = await publish(raw(textA)), b = await publish(raw(textB));
    await confirm(a, '小张'); await confirm(a, '小李');
    final before = await s.q('SELECT * FROM relations ORDER BY fact_key');
    expect(before, hasLength(2), reason: '确认别名已连带重建另一张卡的关系');
    final signature = (await identities(a)).single['signature'];
    expect((await identities(b)).single['signature'], signature);
    final command = await corrections.rejectRelation(before.first['fact_key'] as String);
    expect(await s.q('SELECT * FROM relations'), isEmpty);
    await run(b, raw(textB));
    expect(await s.q('SELECT * FROM relations'), isEmpty);
    expect((await s.q('SELECT * FROM rejection_rules WHERE origin_command_id=?', [command])).single,
        allOf(containsPair('kind', 'relation'), containsPair('rule_key', signature)));
    await UndoCommands(s).undo(command);
    expect(await s.q('SELECT * FROM relations ORDER BY fact_key'), before);
  });

  test('S5 在写入部分大事后意外失败：子事务回滚，必需阶段以 partial 完整发布', () async {
    final first = await publish(raw13());
    for (final alias in ['表哥', '表嫂', '老周']) { await confirm(first, alias); }
    await s.x("CREATE TRIGGER fail_s5 BEFORE INSERT ON relations BEGIN SELECT RAISE(ABORT, 'S5 failure'); END");
    final card = await publish(raw13(), result: RunResult.partial);
    final current = (await s.q('SELECT * FROM cards WHERE id=?', [card])).single;
    expect(current, allOf(containsPair('analysis_state', 'partial'), containsPair('projection_revision', 1)));
    expect(current['current_run_id'], isNotNull);
    final run = (await s.q('SELECT * FROM analysis_runs WHERE id=?', [current['current_run_id']])).single;
    expect(run['outcome'], 'partial');
    expect(run['finished_utc_ms'], isNotNull);
    expect((await s.q("SELECT * FROM processing_jobs WHERE kind='analyze_card' AND subject_id=?", [card])).single,
        allOf(containsPair('state', 'done'), containsPair('lease_token', null), containsPair('last_error_class', null)));
    expect(await identities(card), isEmpty, reason: '回滚本次 S5 的全部身份与投影，不留半份大事');
    expect(await milestones(card), isEmpty);
    expect(await s.q('SELECT * FROM events WHERE card_id=?', [card]), hasLength(1));
    expect(await s.q('SELECT m.id,m.evidence_key AS event_key,m.person_id,m.pending_key AS pending_person_key,m.role,m.surface,m.descriptor,m.source,m.selectors FROM card_people m JOIN events e ON e.event_key=m.evidence_key WHERE e.card_id=?', [card]), hasLength(3));
    expect(await s.q('SELECT * FROM run_outputs WHERE run_id=?', [current['current_run_id']]), hasLength(2));
    expect(await milestones(first), hasLength(1), reason: '其它卡片保持原样');
    expect(await runner.runNext(), isNull);
    expect(await s.q('PRAGMA foreign_key_check'), isEmpty);
  });
}
