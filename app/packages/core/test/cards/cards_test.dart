import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:drift/native.dart';
import 'package:test/test.dart';
import 'package:timezone/data/latest.dart' as tzdata;
import 'package:zizhuan_core/cards/src/cards.dart';
import 'package:zizhuan_core/legacy/extraction/src/corrections/corrections.dart';
import 'package:zizhuan_core/people/src/commands/people.dart';
import 'package:zizhuan_core/base/src/clock.dart';
import 'package:zizhuan_core/base/src/ids.dart';
import 'package:zizhuan_core/infra/src/db/database.dart';
import 'package:zizhuan_core/legacy/extraction/src/pipeline/audit.dart';
import 'package:zizhuan_core/legacy/extraction/src/pipeline/queue.dart';
import 'package:zizhuan_core/legacy/extraction/src/pipeline/runner.dart';
import 'package:zizhuan_core/infra/src/db/store.dart';

import '../people/people_test.dart' show extraction, person, mention;
import '../legacy/extraction/pipeline_test.dart' show FakeExtractor;
import 'package:zizhuan_core/infra/src/jobs/service_pause.dart';
import 'package:zizhuan_core/infra/src/commands/command_log.dart';
import 'package:zizhuan_core/assembly/assembly.dart';
import '../support/convert_check.dart';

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
    clock = FakeClock(DateTime.utc(2026, 11, 17, 12).millisecondsSinceEpoch);
    s = assembledStore(db, clock, newId: sequentialIds('card'));
    cards = cardCommands(s);
    fx = FakeExtractor();
    runner = Runner(s, fx, schema);
  });
  tearDown(() => db.close());
  tearDown(() => checkPeopleConversion(s)); // 第 5 步对拍；后注册的先执行，在关库之前

  Map response(String text) {
    final raw = extraction(text, [person('p', '小张')], [[mention('p')]]);
    (raw['events'] as List).single['time_mentions'] = [{'surface': '昨天', 'occurrence': 1, 'role': 'when', 'target': 'event'}];
    return raw;
  }
  Future<String> publish() async {
    final c = await cards.writeCard('昨天和小张吃饭。');
    fx.script.add((text) => (error: null, raw: response(text)));
    expect(await runner.runNext(), RunResult.done);
    return c;
  }
  Future<Row> card(String id) async => (await s.q('SELECT * FROM cards WHERE id=?', [id])).single;
  Future<Row> pending(String id) async => (await s.q('SELECT * FROM pending_confirmations WHERE card_id=?', [id])).single;
  Future<List<Row>> jobs(String id) => s.q("SELECT * FROM processing_jobs WHERE kind='analyze_card' AND subject_id=? ORDER BY rowid", [id]);
  Future<List<Object>> projection(String id) async => [
    await s.q('SELECT * FROM events WHERE card_id=? ORDER BY ordinal', [id]),
    await s.q('SELECT m.evidence_key AS event_key, m.person_id, m.pending_key AS pending_person_key, m.role, m.surface, m.descriptor, m.source, m.selectors '
        'FROM card_people m JOIN events e ON e.event_key=m.evidence_key WHERE e.card_id=?', [id]),
    await s.q('SELECT a.span_start, a.span_end FROM (SELECT m0.id AS mention_id, j.value ->> 0 AS span_start, j.value ->> 1 AS span_end FROM card_people m0, json_each(m0.spans_json) j) a JOIN card_people m ON m.id=a.mention_id JOIN events e ON e.event_key=m.evidence_key WHERE e.card_id=? ORDER BY a.span_start', [id]),
  ];
  Future<String> dump() async {
    final tables = await s.q("SELECT name FROM sqlite_master WHERE type='table' AND name NOT LIKE 'sqlite_%' AND name NOT GLOB 'search_index*' AND name<>'search_dirty' ORDER BY name");
    return jsonEncode({for (final t in tables) t['name'] as String: await s.q('SELECT * FROM "${t['name']}" ORDER BY rowid')});
  }

  test('关闭自动识别：paused 且无任务；服务恢复和启动审计不改状态，手动识别正常排队', () async {
    final c = await cards.writeCard('暂不识别。', autoAnalyze: false), saved = await card(c);
    expect(saved['analysis_state'], 'paused');
    expect(await jobs(c), isEmpty);
    await s.x('INSERT INTO settings (name, value_json) VALUES (?, ?)', [pausedSetting, '{}']);
    await resumeModelService(s);
    expect(await JobQueue(s).paused, isFalse);
    expect((await startupAudit(s)).clean, isTrue);
    expect(await card(c), saved);
    expect(await jobs(c), isEmpty);
    expect(await JobQueue(s).claim(), isNull);
    await cards.reanalyze(c);
    expect(await card(c), allOf(containsPair('analysis_state', 'queued'), containsPair('analysis_generation', (saved['analysis_generation'] as int) + 1)));
    expect((await jobs(c)).single, allOf(containsPair('state', 'queued'), containsPair('target_revision', saved['revision'])));
    expect((await JobQueue(s).claim())!.cardId, c);
  });

  test('补记昨天 21:00：按指定输入时间和日界线归属，创建时间仍为现在', () async {
    final input = DateTime.utc(2026, 11, 16, 13).millisecondsSinceEpoch; // 上海昨天 21:00
    final c = await cards.writeCard('补记昨天的事。', inputUtcMs: input);
    expect(await card(c), allOf(containsPair('input_utc_ms', input), containsPair('input_offset_min', 480),
        containsPair('record_date', '2026-11-16'), containsPair('created_utc_ms', s.now), containsPair('updated_utc_ms', s.now)));
    expect((await jobs(c)).single['state'], 'queued');
  });

  test('写卡片和改记录时间均拒绝超前超过一分钟，恰好一分钟允许，拒绝不写库', () async {
    final future = s.now + 60001, before = await dump();
    await expectLater(cards.writeCard('未来的记录。', inputUtcMs: future), throwsA(isA<CommandRejected>().having((e) => e.reason, 'reason', 'future')));
    expect(await dump(), before);
    final c = await cards.writeCard('一分钟内。', inputUtcMs: s.now + 60000), existing = await dump();
    expect((await card(c))['input_utc_ms'], s.now + 60000);
    await expectLater(cards.editInputTime(c, future, expectedRevision: 1), throwsA(isA<CommandRejected>().having((e) => e.reason, 'reason', 'future')));
    expect(await dump(), existing);
  });

  test('改记录时间归档旧版本、按卡片时区重算偏移和日期、重排任务；锚点与绝对时间覆盖保留', () async {
    final c = await cards.writeCard('昨天和小张吃饭。', tzName: 'America/New_York');
    fx.script.add((text) => (error: null, raw: response(text)));
    expect(await runner.runNext(), RunResult.done);
    final e = (await s.q('SELECT * FROM events WHERE card_id=?', [c])).single;
    await CorrectionCommands(s).overrideEventTime(c, e['event_key'] as String,
        (date: '2026-11-20', precision: 'day', startMin: null, endMin: null), expectedRevision: 1, expectedRunId: (await card(c))['current_run_id'] as String);
    await cards.reanalyze(c); // 尚未领取的旧任务也必须被本次编辑取消。
    final old = await card(c), identities = await s.q('SELECT * FROM event_identities WHERE card_id=?', [c]), overrides = await s.q('SELECT * FROM card_person_overrides WHERE card_id=?', [c]);
    final input = DateTime.utc(2026, 7, 1, 1).millisecondsSinceEpoch; // 纽约夏令时 6/30 21:00
    clock.advance(const Duration(seconds: 2));
    await cards.editInputTime(c, input, expectedRevision: 1);
    expect(await card(c), allOf([containsPair('revision', 2), containsPair('analysis_generation', (old['analysis_generation'] as int) + 1),
        containsPair('record_date', '2026-06-30'), containsPair('input_utc_ms', input), containsPair('input_tz', 'America/New_York'),
        containsPair('input_offset_min', -240), containsPair('analysis_state', 'queued'), containsPair('projection_revision', 1)]));
    expect((await s.q('SELECT * FROM card_revisions WHERE card_id=?', [c])).single, {
      'card_id': c, 'revision': 1, 'content': old['content'], 'input_utc_ms': old['input_utc_ms'], 'input_tz': old['input_tz'],
      'input_offset_min': -300, 'edited_utc_ms': s.now,
    });
    expect((await jobs(c)).map((j) => j['state']), ['done', 'cancelled', 'queued']);
    expect((await jobs(c)).last['target_revision'], 2);
    expect(await s.q('SELECT * FROM event_identities WHERE card_id=?', [c]), identities);
    expect(await s.q('SELECT * FROM card_person_overrides WHERE card_id=?', [c]), overrides);
    fx.script.add((text) => (error: null, raw: response(text)));
    expect(await runner.runNext(), RunResult.done);
    final time = jsonDecode((await s.q("SELECT payload_json FROM run_outputs WHERE run_id=? AND stage='time'", [(await card(c))['current_run_id']])).single['payload_json'] as String) as Map;
    expect(((time['events'] as List).single as Map)['occurrence_date'], '2026-06-29');
    final projected = (await s.q('SELECT * FROM events WHERE card_id=?', [c])).single;
    expect([projected['occurs_source'], projected['occurrence_date']], ['user', '2026-11-20']);
    expect(await s.q('SELECT * FROM card_person_overrides WHERE card_id=?', [c]), overrides);
  });

  test('改记录时间相同值无操作；revision 不符或卡片已删除均拒绝且库不变', () async {
    final c = await publish(), original = await card(c), before = await dump();
    await cards.editInputTime(c, original['input_utc_ms'] as int, expectedRevision: 1);
    expect(await dump(), before);
    final input = s.now - const Duration(days: 1).inMilliseconds;
    await expectLater(cards.editInputTime(c, input, expectedRevision: 2), throwsA(isA<CommandRejected>().having((e) => e.reason, 'reason', 'revision_conflict')));
    expect(await dump(), before);
    await cards.deleteCard(c);
    final deleted = await dump();
    await expectLater(cards.editInputTime(c, input, expectedRevision: 1), throwsA(isA<CommandRejected>().having((e) => e.reason, 'reason', 'deleted')));
    expect(await dump(), deleted);
  });

  test('有当前 run 的卡恢复：投影重建、同 ID 待确认重开，不发模型请求；未删除卡无操作', () async {
    final c = await publish(), live = await card(c), oldPending = await pending(c), before = await projection(c);
    await cards.restoreCard(c);
    expect(await card(c), live);
    await cards.deleteCard(c);
    expect((await pending(c))['state'], 'expired');
    await s.x('DELETE FROM events WHERE card_id=?', [c]); // 投影可丢弃，恢复必须能从当前轮次重建。
    clock.advance(const Duration(seconds: 2));
    await cards.restoreCard(c);
    expect(await projection(c), before);
    expect(await pending(c), oldPending);
    expect(await card(c), allOf(containsPair('deleted_utc_ms', null), containsPair('purge_after_utc_ms', null),
        containsPair('current_run_id', live['current_run_id']), containsPair('analysis_state', 'done')));
    expect(await jobs(c), hasLength(1));
    expect(fx.calls, hasLength(1));
  });

  test('无 run 或已有结果代际落后的卡恢复：清删除标记并为当前版本重新排队', () async {
    final stale = await publish(), oldRun = (await card(stale))['current_run_id'];
    await cards.reanalyze(stale);
    await cards.deleteCard(stale);
    await cards.restoreCard(stale);
    final staleJob = (await jobs(stale)).last;
    expect(staleJob, allOf(containsPair('state', 'queued'), containsPair('target_revision', 1), containsPair('generation', 2), containsPair('run_id', null)));
    expect(await card(stale), allOf(containsPair('analysis_state', 'queued'), containsPair('current_run_id', oldRun), containsPair('deleted_utc_ms', null)));
    final fresh = await cards.writeCard('尚未识别。');
    await cards.deleteCard(fresh);
    await cards.restoreCard(fresh);
    expect((await jobs(fresh)).map((j) => j['state']), ['cancelled', 'queued']);
    expect(await card(fresh), allOf(containsPair('current_run_id', null), containsPair('analysis_state', 'queued'), containsPair('purge_after_utc_ms', null)));
    expect((await jobs(fresh)).last['run_id'], isNull);
    expect(fx.calls, hasLength(1));
  });

  test('彻底删除只限回收站：卡片及各层级联行消失，全局人物/别名/规则保留且来源置空', () async {
    final c = await publish();
    await cards.editCard(c, '昨天和小张吃面。', expectedRevision: 1);
    fx.script.add((text) => (error: null, raw: response(text)));
    expect(await runner.runNext(), RunResult.done);
    final p = await pending(c);
    final confirmed = await peopleCommands(s).confirmPerson(p['id'] as String, const NewPerson(), generation: p['generation'] as int);
    await s.x("INSERT INTO people (id, display_name, palette_id, confirmed_utc_ms) VALUES ('manual', '手建人物', 0, ?)", [s.now]);
    await s.x("INSERT INTO rejection_rules (id, kind, rule_key, rejected_utc_ms, origin_command_id) VALUES ('global', 'not_a_person', '其它写法', ?, ?)", [s.now, confirmed.commandId]);
    final people = await s.q('SELECT * FROM people ORDER BY id'), live = await card(c);
    await expectLater(cards.purgeCard(c), throwsA(isA<CommandRejected>().having((e) => e.reason, 'reason', 'not_deleted')));
    expect(await card(c), live);
    final ownedTables = ['cards', 'card_revisions', 'event_identities', 'analysis_runs', 'run_outputs', 'events', 'card_people',
      'temporal_mentions', 'temporal_resolutions', 'pending_confirmations', 'card_person_overrides', 'command_log'];
    for (final table in ownedTables) { expect(await s.q('SELECT 1 FROM $table'), isNotEmpty, reason: '$table 确实有待清除数据'); }
    await cards.deleteCard(c);
    await cards.purgeCard(c);
    for (final table in ownedTables) { expect(await s.q('SELECT 1 FROM $table'), isEmpty, reason: table); }
    expect(await s.q('SELECT * FROM people ORDER BY id'), people);
    expect((await s.q('SELECT person_id, origin_command_id FROM person_aliases')).single, {'person_id': confirmed.personId, 'origin_command_id': null});
    expect((await s.q('SELECT rule_key, origin_command_id FROM rejection_rules')).single, {'rule_key': '其它写法', 'origin_command_id': null});
    expect((await jobs(c)).every((j) => j['run_id'] == null && j['lease_token'] == null), isTrue);
    expect(await s.q('PRAGMA foreign_key_check'), isEmpty);
  });

  test('purgeExpired 返回删除卡片数，只删到期软删除卡，保留未到期及正常卡', () async {
    final due1 = await publish(), live = await cards.writeCard('正常卡。'), due2 = await cards.writeCard('到期二。');
    await cards.deleteCard(due1); await cards.deleteCard(due2);
    clock.advance(const Duration(days: 1));
    final future = await cards.writeCard('未到期。');
    await cards.deleteCard(future);
    clock.advance(const Duration(days: 29));
    expect((await card(due1))['purge_after_utc_ms'], s.now);
    expect(await cards.purgeExpired(), 2);
    expect((await s.q('SELECT id FROM cards')).map((c) => c['id']).toSet(), {live, future});
    expect(await cards.purgeExpired(), 0);
  });

  test('模型请求进行中先软删除再彻底删除，迟到执行干净放弃，无脏投影且 runner 不挂起', () async {
    final c = await cards.writeCard('昨天和小张吃饭。'), gate = Completer<void>();
    fx.script.add((text) async { await gate.future; return (error: null, raw: response(text)); });
    final j = (await JobQueue(s).claim())!, called = fx.nextCall;
    final running = runner.run(j);
    await called;
    expect((await jobs(c)).single['state'], 'running');
    await cards.deleteCard(c);
    await cards.purgeCard(c);
    gate.complete();
    expect(await running.timeout(const Duration(seconds: 5)), RunResult.lost);
    for (final table in ['cards', 'analysis_runs', 'run_outputs', 'events', 'card_people', 'pending_confirmations']) {
      expect(await s.q('SELECT 1 FROM $table'), isEmpty, reason: table);
    }
    expect((await jobs(c)).single, allOf(containsPair('state', 'cancelled'), containsPair('run_id', null), containsPair('lease_token', null)));
    expect(await runner.runNext(), isNull);
    expect(fx.calls, hasLength(1));
    expect(await s.q('PRAGMA foreign_key_check'), isEmpty);
  });
}
