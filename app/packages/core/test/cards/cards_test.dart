import 'dart:convert';

import 'package:drift/native.dart';
import 'package:test/test.dart';
import 'package:timezone/data/latest.dart' as tzdata;
import 'package:zizhuan_core/assembly/assembly.dart';
import 'package:zizhuan_core/base/src/clock.dart';
import 'package:zizhuan_core/base/src/ids.dart';
import 'package:zizhuan_core/cards/src/cards.dart';
import 'package:zizhuan_core/infra/src/commands/command_log.dart';
import 'package:zizhuan_core/infra/src/db/database.dart';
import 'package:zizhuan_core/infra/src/db/store.dart';
import 'package:zizhuan_core/infra/src/jobs/job_queue.dart';
import 'package:zizhuan_core/infra/src/jobs/service_pause.dart';
import 'package:zizhuan_core/people/src/commands/people.dart';
import 'package:zizhuan_core/people/src/people_card_collaborator.dart';
import 'package:zizhuan_core/people/src/pipeline/day_people_jobs.dart';
import 'package:zizhuan_core/people/src/projection/card_people_source.dart';

import '../people/day_people_runner_test.dart' show FakePeople;
import '../support/people_source.dart';

void main() {
  setUpAll(tzdata.initializeTimeZones);
  late AppDb db;
  late Store s;
  late FakeClock clock;
  late CardCommands cards;

  setUp(() {
    db = assembledDb(NativeDatabase.memory());
    clock = FakeClock(DateTime.utc(2026, 11, 17, 12).millisecondsSinceEpoch);
    s = assembledStore(db, clock, newId: sequentialIds('card'));
    cards = cardCommands(s);
  });
  tearDown(() => db.close());

  Map found(String text) => extraction(text, [person('p', '小张')], [[mention('p')]]);
  Future<String> publish() async {
    final c = await cards.writeCard('昨天和小张吃饭。');
    await publishSource(s, c, found('昨天和小张吃饭。'));
    return c;
  }
  Future<Row> card(String id) async => (await s.q('SELECT * FROM cards WHERE id=?', [id])).single;
  Future<Row> state(String id) async => (await cardPeopleState(s, id))!;
  Future<Row> pending(String id) async => (await s.q('SELECT * FROM pending_confirmations WHERE card_id=?', [id])).single;
  // 这一天要认、还没放弃的卡
  Future<List<Object?>> wanted(String id) async => [for (final c in await dayPeopleCards(s, (await card(id))['record_date'] as String)) c['id']];
  // 人物结果，不含每次重建都会换的行 id
  Future<List<Row>> projection(String id) async => [
    for (final r in await s.q('SELECT * FROM card_people WHERE card_id=? ORDER BY rowid', [id])) {...r}..remove('id'),
  ];
  Future<String> dump() async {
    final tables = await s.q("SELECT name FROM sqlite_master WHERE type='table' AND name NOT LIKE 'sqlite_%' AND name NOT GLOB 'search_index*' AND name<>'search_dirty' ORDER BY name");
    return jsonEncode({for (final t in tables) t['name'] as String: await s.q('SELECT * FROM "${t['name']}" ORDER BY rowid')});
  }

  test('先只保存原文：不认人；服务恢复、启动恢复、改正文、改时间都不取消暂停；手动认人才取消，并且马上认', () async {
    final c = await cards.writeCard('暂不识别。', autoAnalyze: false);
    expect([(await state(c))['paused'], (await state(c))['generation'], await wanted(c)], [1, 1, isEmpty]);
    await s.x('INSERT INTO settings (name, value_json) VALUES (?, ?)', [pausedSetting, '{}']);
    await resumeModelService(s);
    expect([await servicePaused(s), await requeueInterruptedJobs(s)], [false, 0]);
    expect([(await state(c))['paused'], await enqueueDayPeople(s)], [1, 0]);
    await cards.editCard(c, '暂不识别，改了几个字。', expectedRevision: 1);
    await cards.editInputTime(c, s.now - 60000, expectedRevision: 2);
    expect([(await state(c))['paused'], (await state(c))['generation'], await enqueueDayPeople(s)], [1, 3, 0], reason: '改几个字不会把内容发出去');
    expect(await recognizeCardPeople(s, c), isTrue);
    expect([(await state(c))['paused'], (await state(c))['generation'], (await state(c))['requested_utc_ms']], [0, 4, 0]);
    expect([await wanted(c), [for (final j in await s.q("SELECT state FROM processing_jobs WHERE kind='day_people'")) j['state']], await enqueueDayPeople(s)],
        [[c], ['queued'], 0], reason: '手动的不等到期：马上排上（2026-12-12）');
  });

  test('手动认人：已删除、不存在的卡不行', () async {
    final c = await cards.writeCard('和小张吃饭。');
    await cards.deleteCard(c);
    final before = await dump();
    expect([await recognizeCardPeople(s, c), await recognizeCardPeople(s, '没有')], [false, false]);
    expect(await dump(), before);
  });

  test('补记昨天 21:00：按指定输入时间和日界线归属，创建时间仍为现在；这天要认人', () async {
    final input = DateTime.utc(2026, 11, 16, 13).millisecondsSinceEpoch; // 上海昨天 21:00
    final c = await cards.writeCard('补记昨天的事。', inputUtcMs: input);
    expect(await card(c), allOf(containsPair('input_utc_ms', input), containsPair('input_offset_min', 480),
        containsPair('record_date', '2026-11-16'), containsPair('created_utc_ms', s.now), containsPair('updated_utc_ms', s.now)));
    expect([(await state(c))['requested_utc_ms'], await wanted(c)], [s.now, [c]]);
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

  test('改记录时间归档旧版本、按卡片时区重算偏移和日期、重新认人；人物纠正的锚点保留；旧结果等新结果发布前不显示', () async {
    final c = await cards.writeCard('昨天和小张吃饭。', tzName: 'America/New_York');
    await publishSource(s, c, found('昨天和小张吃饭。'));
    final p = await pending(c);
    await peopleCommands(s).confirmPerson(p['id'] as String, const NewPerson(), generation: p['generation'] as int);
    final old = await card(c), overrides = await s.q('SELECT * FROM card_person_overrides WHERE card_id=?', [c]), observation = (await state(c))['observation_id'];
    expect(overrides, isNotEmpty);
    final input = DateTime.utc(2026, 7, 1, 1).millisecondsSinceEpoch; // 纽约夏令时 6/30 21:00
    clock.advance(const Duration(seconds: 2));
    await cards.editInputTime(c, input, expectedRevision: 1);
    expect(await card(c), allOf([containsPair('revision', 2), containsPair('record_date', '2026-06-30'), containsPair('input_utc_ms', input),
        containsPair('input_tz', 'America/New_York'), containsPair('input_offset_min', -240)]));
    expect((await s.q('SELECT * FROM card_revisions WHERE card_id=?', [c])).single, {
      'card_id': c, 'revision': 1, 'content': old['content'], 'input_utc_ms': old['input_utc_ms'], 'input_tz': old['input_tz'],
      'input_offset_min': -300, 'edited_utc_ms': s.now,
    });
    expect([(await state(c))['generation'], (await state(c))['observation_id'], await wanted(c)], [2, observation, [c]]);
    expect(await currentCardPeople(s, await card(c)), isNull, reason: '版本变了，旧观察不再有效');
    expect(await s.q('SELECT * FROM card_person_overrides WHERE card_id=?', [c]), overrides);
    await publishSource(s, c, found('昨天和小张吃饭。'));
    expect((await currentCardPeople(s, await card(c)))!.version.revision, 2);
    expect((await projection(c)).single, containsPair('source', 'user'), reason: '确认过的人照样认出来');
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

  test('当前版本认过人的卡恢复：人物结果重建、同 ID 待确认重开，不再认一次；未删除卡无操作', () async {
    final c = await publish(), live = await dump(), oldPending = await pending(c), before = await projection(c), was = await state(c);
    await cards.restoreCard(c);
    expect(await dump(), live);
    await cards.deleteCard(c);
    expect((await pending(c))['state'], 'expired');
    await s.x('DELETE FROM card_people WHERE card_id=?', [c]); // 人物结果可丢弃，恢复必须能从来源重建
    clock.advance(const Duration(seconds: 2));
    await cards.restoreCard(c);
    expect(await projection(c), before);
    expect(await pending(c), oldPending);
    expect(await card(c), allOf(containsPair('deleted_utc_ms', null), containsPair('purge_after_utc_ms', null)));
    expect([await state(c), await wanted(c)], [was, isEmpty]);
  });

  test('恢复时：没认过的、版本变过的重新认；原来点过重新认人的仍然要认，旧结果照常显示', () async {
    final again = await publish();
    await recognizeCardPeople(s, again);
    final observation = (await state(again))['observation_id'];
    await cards.deleteCard(again);
    await cards.restoreCard(again);
    expect([(await state(again))['observation_id'], (await state(again))['generation'], (await wanted(again)).contains(again)], [observation, 2, true]);
    expect((await pending(again))['state'], 'open', reason: '新结果出来之前，旧结果照常显示');

    final fresh = await cards.writeCard('尚未认人。'), edited = await publish();
    await cards.editCard(edited, '昨天和小张吃面。', expectedRevision: 1);
    for (final c in [fresh, edited]) {
      final generation = (await state(c))['generation'] as int;
      await cards.deleteCard(c);
      expect((await wanted(c)).contains(c), isFalse);
      await cards.restoreCard(c);
      expect([(await state(c))['generation'], (await wanted(c)).contains(c)], [generation + 1, true]);
    }
  });

  test('彻底删除只限回收站：卡片及各层级联行消失，全局人物/别名/规则保留且来源置空', () async {
    final c = await publish();
    await cards.editCard(c, '昨天和小张吃面。', expectedRevision: 1);
    await publishSource(s, c, found('昨天和小张吃面。'));
    final p = await pending(c);
    final confirmed = await peopleCommands(s).confirmPerson(p['id'] as String, const NewPerson(), generation: p['generation'] as int);
    await recognizeCardPeople(s, c);
    expect((await s.q("SELECT 1 FROM processing_jobs WHERE kind='day_people' AND state='queued'")).length, 1); // 手动认人马上排上；排好的批次也跟着卡片删除
    await s.x("INSERT INTO people (id, display_name, palette_id, confirmed_utc_ms) VALUES ('manual', '手建人物', 0, ?)", [s.now]);
    await s.x("INSERT INTO rejection_rules (id, kind, rule_key, rejected_utc_ms, origin_command_id) VALUES ('global', 'not_a_person', '其它写法', ?, ?)", [s.now, confirmed.commandId]);
    final people = await s.q('SELECT * FROM people ORDER BY id'), live = await card(c);
    await expectLater(cards.purgeCard(c), throwsA(isA<CommandRejected>().having((e) => e.reason, 'reason', 'not_deleted')));
    expect(await card(c), live);
    final ownedTables = ['cards', 'card_revisions', 'card_people', 'card_people_state', 'card_person_refs', 'card_person_occurrences',
      'card_person_segments', 'day_people_batch', 'pending_confirmations', 'card_person_overrides', 'command_log'];
    for (final table in ownedTables) { expect(await s.q('SELECT 1 FROM $table'), isNotEmpty, reason: '$table 确实有待清除数据'); }
    await cards.deleteCard(c);
    await cards.purgeCard(c);
    for (final table in ownedTables) { expect(await s.q('SELECT 1 FROM $table'), isEmpty, reason: table); }
    expect(await s.q('SELECT * FROM people ORDER BY id'), people);
    expect((await s.q('SELECT person_id, origin_command_id FROM person_aliases')).single, {'person_id': confirmed.personId, 'origin_command_id': null});
    expect((await s.q('SELECT rule_key, origin_command_id FROM rejection_rules')).single, {'rule_key': '其它写法', 'origin_command_id': null});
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

  test('认人请求途中先软删除再彻底删除：迟到的结果干净放弃，没有残留数据，执行器不挂起', () async {
    final c = await cards.writeCard('昨天和小郝吃饭。');
    await recognizeCardPeople(s, c);
    final model = FakePeople();
    model.during = () async {
      await cards.deleteCard(c);
      await cards.purgeCard(c);
    };
    final runner = dayPeopleRunner(s, model);
    expect(await runner.runNext(), JobRunResult.done);
    expect(model.requests, hasLength(1));
    for (final table in ['cards', 'card_people_state', 'card_person_refs', 'card_people', 'pending_confirmations', 'day_people_batch']) {
      expect(await s.q('SELECT 1 FROM $table'), isEmpty, reason: table);
    }
    expect(await runner.runNext(), isNull);
    expect(await s.q('PRAGMA foreign_key_check'), isEmpty);
  });
}
