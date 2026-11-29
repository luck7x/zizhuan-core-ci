import 'dart:convert';

import 'package:drift/native.dart';
import 'package:test/test.dart';
import 'package:timezone/data/latest.dart' as tzdata;
import 'package:zizhuan_core/legacy/extraction/src/ai/extract_v3_assets.dart';
import 'package:zizhuan_core/cards/src/cards.dart';
import 'package:zizhuan_core/legacy/extraction/src/corrections/corrections.dart';
import 'package:zizhuan_core/legacy/threads/src/commands/threads.dart';
import 'package:zizhuan_core/legacy/extraction/src/corrections/undo.dart';
import 'package:zizhuan_core/base/src/clock.dart';
import 'package:zizhuan_core/base/src/ids.dart';
import 'package:zizhuan_core/infra/src/db/database.dart';
import 'package:zizhuan_core/legacy/threads/src/domain/progress.dart';
import 'package:zizhuan_core/legacy/extraction/src/pipeline/runner.dart';
import 'package:zizhuan_core/infra/src/db/store.dart';
import 'package:zizhuan_core/legacy/threads/src/projection/threads.dart' show readThreadProgress, recomputeThreads;

import '../extraction/pipeline_test.dart' show FakeExtractor, fakeV3;
import 'package:zizhuan_core/infra/src/commands/command_log.dart';
import 'package:zizhuan_core/assembly/assembly.dart';

void main() {
  setUpAll(tzdata.initializeTimeZones);
  late AppDb db;
  late Store s;
  late FakeClock clock;
  late ThreadCommands threads;
  late CardCommands cards;
  late UndoCommands undo;
  late FakeExtractor fx;
  late Runner runner;
  setUp(() {
    db = assembledDb(NativeDatabase.memory());
    clock = FakeClock(DateTime.utc(2026, 11, 18, 12).millisecondsSinceEpoch);
    s = assembledStore(db, clock, newId: sequentialIds('thread'));
    cards = cardCommands(s);
    threads = ThreadCommands(s);
    undo = UndoCommands(s);
    fx = FakeExtractor();
    runner = Runner(s, fx, extractV3Schema);
  });
  tearDown(() => db.close());

  Future<String> publish([String text = '看了一套房子。', String tense = 'past', int? input]) async {
    final card = await cards.writeCard(text, inputUtcMs: input);
    fx.script.add((t) {
      final raw = fakeV3(t);
      for (final event in (raw['events'] as List).cast<Map>()) { event['tense'] = tense; }
      return (error: null, raw: raw);
    });
    expect(await runner.runNext(), RunResult.done);
    return card;
  }
  Future<void> rerun(String card, {bool enqueue = true}) async {
    if (enqueue) await cards.reanalyze(card);
    expect(await runner.runNext(), RunResult.done);
  }
  Future<List<Row>> events(String card) => s.q('SELECT * FROM events WHERE card_id=? ORDER BY ordinal', [card]);
  Future<String> event(String card) async => (await events(card)).first['event_key'] as String;
  Future<Row> thread(String id) async => (await s.q('SELECT * FROM threads WHERE id=?', [id])).single;
  Future<List<Row>> links(String id) => s.q("SELECT * FROM thread_event_links WHERE thread_id=? AND state='linked' ORDER BY event_key", [id]);
  Future<List<Row>> checkins(String id) => s.q("SELECT * FROM pending_confirmations WHERE thread_id=? AND kind='checkin' ORDER BY rowid", [id]);
  Future<List<Row>> statusHistory(String id) => s.q('SELECT * FROM thread_status_history WHERE thread_id=? ORDER BY rowid', [id]);
  Future<String> createCommand(String id) async => (await s.q("SELECT id FROM command_log WHERE kind='createThread' AND json_extract(args_json,'\$.newThreadId')=?", [id])).single['id'] as String;
  Future<String> dump() async {
    final tables = await s.q("SELECT name FROM sqlite_master WHERE type='table' AND name NOT LIKE 'sqlite_%' AND name NOT GLOB 'search_index*' AND name<>'search_dirty' ORDER BY name");
    return jsonEncode({for (final t in tables) t['name'] as String: await s.q('SELECT * FROM "${t['name']}" ORDER BY rowid')});
  }
  Matcher rejected(String reason) => throwsA(isA<CommandRejected>().having((e) => e.reason, 'reason', reason));

  test('有效进展和阈值纯规则：同日去重、最近八个间隔、中位数三倍且限制 14–90 天', () {
    final origin = DateTime.utc(2026, 1, 1);
    List<ThreadProgress> points(List<int> days) => [for (var i = 0; i < days.length; i++)
      ThreadProgress('c$i', 'e$i', origin.add(Duration(days: days[i])).millisecondsSinceEpoch, origin.add(Duration(days: days[i])).toIso8601String().substring(0, 10))];
    expect(progressIntervals(points([0, 0, 10, 20, 30, 40])), [10, 10, 10, 10]);
    expect(staleAfterDays(points([0, 10, 20, 30])), 14);
    expect(staleAfterDays(points([0, 10, 20, 30, 40])), 30);
    expect(staleAfterDays(points([0, 100, 200, 300, 400])), 90);
    expect(progressIntervals(points([0, 50, 100, 110, 120, 130, 140, 150, 160, 170, 180])), List.filled(8, 10));
    expect(effectiveProgressTime(state: 'linked', kind: 'progress', tense: 'past', occursStatus: 'ambiguous',
        occursStartUtcMs: clock.ms - 100000, inputUtcMs: clock.ms - 100, clock: clock), clock.ms - 100);
    expect(effectiveProgressTime(state: 'linked', kind: 'progress', tense: 'past', occursStatus: 'resolved',
        occursStartUtcMs: clock.ms + 1, inputUtcMs: clock.ms, clock: clock), isNull);
  });

  test('找房子归入三张卡，15 天后没有下文且只问一次，回答 continuing 恢复 active', () async {
    final id = await threads.createThread('找房子', aliases: ['租房']);
    for (var i = 0; i < 3; i++) {
      final card = await publish();
      await threads.linkThread(await event(card), id);
      if (i != 2) clock.advance(const Duration(days: 1));
    }
    expect(cardProgress(await readThreadProgress(s, id)), hasLength(3));
    clock.advance(const Duration(days: 15));
    await evaluateThreads(s);
    expect((await thread(id))['status'], 'no_followup');
    final pending = (await checkins(id)).single;
    expect(pending['dedupe_key'], startsWith('checkin:$id:'));
    final history = await s.q('SELECT * FROM thread_status_history ORDER BY rowid');
    await evaluateThreads(s);
    await recomputeThreads(s, [id]);
    expect(await checkins(id), [pending]);
    expect(await s.q('SELECT * FROM thread_status_history ORDER BY rowid'), history);
    await threads.answerCheckin(pending['id'] as String, 'continuing');
    expect((await thread(id))['status'], 'active');
    expect((await checkins(id)).single['state'], 'accepted');
    expect((await s.q('SELECT * FROM thread_status_history ORDER BY rowid DESC LIMIT 1')).single,
        allOf(containsPair('source', 'user'), containsPair('reason', 'checkin'), containsPair('status', 'active')));
    await recomputeThreads(s, [id]);
    expect((await thread(id))['status'], 'active');
  });

  test('continuing 重置 stale 起点：再过 13 天仍 active，超过 14 天阈值才进入新一轮没有下文', () async {
    final id = await threads.createThread('找房子'), card = await publish();
    await threads.linkThread(await event(card), id);
    clock.advance(const Duration(days: 15));
    await evaluateThreads(s);
    final old = (await checkins(id)).single;
    await threads.answerCheckin(old['id'] as String, 'continuing');
    clock.advance(const Duration(days: 13));
    await evaluateThreads(s);
    expect((await thread(id))['status'], 'active');
    expect(await checkins(id), [allOf(containsPair('id', old['id']), containsPair('state', 'accepted'))]);
    clock.advance(const Duration(days: 2));
    await evaluateThreads(s);
    expect((await thread(id))['status'], 'no_followup');
    final rows = await checkins(id);
    expect(rows, hasLength(2));
    expect(rows.last['dedupe_key'], isNot(old['dedupe_key']));
    expect(rows.last['state'], 'open');
  });

  test('重新识别保留人工链接；编辑另一段重映射保留，编辑所属段则待复核而不套用', () async {
    final id = await threads.createThread('课题实验'), card = await publish('完成实验。整理房间。');
    final key = await event(card);
    await threads.linkThread(key, id);
    await rerun(card);
    expect((await links(id)).single['event_key'], key);
    await cards.editCard(card, '完成实验。洗了衣服。', expectedRevision: 1);
    await rerun(card, enqueue: false);
    expect((await links(id)).single['event_key'], key);
    expect((await s.q("SELECT remap_state FROM user_overrides WHERE target_kind='thread_link' AND revoked_utc_ms IS NULL")).single['remap_state'], 'remapped');
    await cards.editCard(card, '取消实验。洗了衣服。', expectedRevision: 2);
    await rerun(card, enqueue: false);
    expect(await links(id), isEmpty);
    expect((await s.q("SELECT remap_state FROM user_overrides WHERE target_kind='thread_link' AND revoked_utc_ms IS NULL")).single['remap_state'], 'needs_review');
  });

  test('软删除移除有效进展并纠正自动恢复，恢复后回来；彻底删除前收集事件线并保留 correction 历史', () async {
    final id = await threads.createThread('课题实验');
    clock.advance(const Duration(days: 1));
    await threads.setThreadStatus(id, 'paused');
    clock.advance(const Duration(days: 1));
    final card = await publish(), key = await event(card);
    await threads.linkThread(key, id);
    expect((await thread(id))['status'], 'active');
    await cards.deleteCard(card);
    expect(await readThreadProgress(s, id), isEmpty);
    expect((await thread(id))['status'], 'paused');
    await cards.restoreCard(card);
    expect((await thread(id))['status'], 'active');
    expect(cardProgress(await readThreadProgress(s, id)), hasLength(1));
    await cards.deleteCard(card);
    await cards.purgeCard(card);
    expect((await thread(id))['status'], 'paused');
    expect(await links(id), isEmpty);
    expect((await s.q('SELECT * FROM thread_status_history ORDER BY rowid DESC LIMIT 1')).single['reason'], 'correction');
    expect(await s.q('SELECT * FROM thread_status_history WHERE evidence_event_key=?', [key]), isEmpty);
    expect(await s.q('PRAGMA foreign_key_check'), isEmpty);
  });

  test('A 换到 B 是一个命令，撤销回 A 并保留关键节点；标记关键节点也能单独撤销', () async {
    final a = await threads.createThread('A'), b = await threads.createThread('B'), card = await publish();
    final key = await event(card);
    await threads.linkThread(key, a);
    final marked = await threads.markKey(key, a, true), command = await threads.linkThread(key, b, fromThreadId: a);
    expect(await links(a), isEmpty);
    expect((await links(b)).single['event_key'], key);
    expect(await s.q('SELECT * FROM user_overrides WHERE origin_command_id=?', [command]), hasLength(2));
    await undo.undo(command);
    expect(await links(b), isEmpty);
    expect((await links(a)).single, allOf(containsPair('event_key', key), containsPair('is_key', 1), containsPair('kind_effective', 'progress')));
    await undo.undo(marked);
    expect((await links(a)).single['is_key'], 0);
  });

  test('恢复最近进展会纠正删除造成的没有下文，重建保持 active；普通回填仍不能恢复没有下文', () async {
    final id = await threads.createThread('课题实验'), backfilled = await threads.createThread('找房子');
    clock.advance(const Duration(days: 15));
    final card = await publish();
    await threads.linkThread(await event(card), id);
    expect((await thread(id))['status'], 'active');
    await cards.deleteCard(card);
    expect((await thread(id))['status'], 'no_followup');
    final pending = (await checkins(id)).single;
    await cards.restoreCard(card);
    expect((await thread(id))['status'], 'active');
    expect((await checkins(id)).single, allOf(containsPair('id', pending['id']), containsPair('state', 'expired')));
    await recomputeThreads(s, [id]);
    expect((await thread(id))['status'], 'active');
    await evaluateThreads(s);
    expect((await thread(backfilled))['status'], 'no_followup');
    final old = await publish('补记昨天看房。', 'past', clock.ms - const Duration(days: 1).inMilliseconds);
    await threads.linkThread(await event(old), backfilled);
    expect((await thread(backfilled))['status'], 'no_followup');
  });

  test('撤销移出恢复最近进展与 active，check-in 过期且历史只追加；归档期间撤销移出后再撤销归档也恢复', () async {
    final id = await threads.createThread('课题实验');
    clock.advance(const Duration(days: 15));
    final card = await publish(), key = await event(card);
    await threads.linkThread(key, id);
    final progress = (await readThreadProgress(s, id)).single, before = await statusHistory(id);
    expect((await thread(id))['status'], 'active');
    clock.advance(const Duration(minutes: 1));
    final command = await threads.unlinkThread(key, id), removed = await statusHistory(id);
    expect((await thread(id))['status'], 'no_followup');
    expect(await readThreadProgress(s, id), isEmpty);
    expect(removed, hasLength(before.length + 1));
    expect(removed.take(before.length).toList(), before);
    expect(removed.last, allOf(containsPair('status', 'no_followup'), containsPair('reason', 'correction')));
    expect(removed.last['effective_utc_ms'] as int, greaterThan(progress.utcMs));
    final pending = (await checkins(id)).single;
    expect(pending['state'], 'open');
    await undo.undo(command);
    expect((await links(id)).single['event_key'], key);
    expect((await thread(id))['status'], 'active');
    expect((await readThreadProgress(s, id)).single.utcMs, progress.utcMs);
    final payload = {...jsonDecode(pending['payload_json'] as String) as Map, 'last_progress_utc_ms': progress.utcMs, 'progress_count': 1};
    expect((await checkins(id)).single, {...pending, 'state': 'expired', 'resolved_utc_ms': s.now, 'payload_json': jsonEncode(payload)});
    final restored = await statusHistory(id);
    expect(restored, hasLength(removed.length + 1));
    expect(restored.take(removed.length).toList(), removed);
    expect(restored.last, allOf(containsPair('status', 'active'), containsPair('source', 'system'),
        containsPair('reason', 'correction'), containsPair('evidence_event_key', key)));
    await recomputeThreads(s, [id]);
    expect(await statusHistory(id), restored);
    expect((await thread(id))['status'], 'active');
    final removedAgain = await threads.unlinkThread(key, id), archive = await threads.archiveThread(id);
    final archivedHistory = await statusHistory(id);
    await undo.undo(removedAgain);
    expect((await thread(id))['archived_utc_ms'], isNotNull);
    expect(await readThreadProgress(s, id), isEmpty);
    await undo.undo(archive);
    expect((await thread(id))['archived_utc_ms'], isNull);
    expect((await thread(id))['status'], 'active');
    expect((await links(id)).single['event_key'], key);
    final expired = await checkins(id);
    expect(expired, hasLength(2), reason: '两次移出对应两次进入没有下文，每次历史记录只生成一行');
    expect(expired.every((p) => p['state'] == 'expired'), isTrue);
    expect(expired.map((p) => p['dedupe_key']).toSet(), hasLength(2));
    expect(expired.singleWhere((p) => p['id'] == pending['id'])['state'], 'expired');
    expect((await statusHistory(id)).take(archivedHistory.length).toList(), archivedHistory);
    expect((await statusHistory(id)).last, allOf(containsPair('status', 'active'), containsPair('reason', 'correction')));
  });

  test('改成顺带一提后没有下文，撤销恢复 progress 与 active，过期 check-in，历史不改写', () async {
    final id = await threads.createThread('课题实验');
    clock.advance(const Duration(days: 15));
    final card = await publish(), key = await event(card);
    await threads.linkThread(key, id);
    final before = await statusHistory(id);
    clock.advance(const Duration(minutes: 1));
    final command = await threads.linkThread(key, id, kind: 'mention');
    expect((await links(id)).single['kind_effective'], 'mention');
    expect(await readThreadProgress(s, id), isEmpty);
    expect((await thread(id))['status'], 'no_followup');
    final pending = (await checkins(id)).single, mentioned = await statusHistory(id);
    expect(pending['state'], 'open');
    expect(mentioned.take(before.length).toList(), before);
    await undo.undo(command);
    expect((await links(id)).single, allOf(containsPair('event_key', key), containsPair('kind_effective', 'progress')));
    expect((await thread(id))['status'], 'active');
    final payload = {...jsonDecode(pending['payload_json'] as String) as Map,
      'last_progress_utc_ms': (await readThreadProgress(s, id)).single.utcMs, 'progress_count': 1};
    expect((await checkins(id)).single, {...pending, 'state': 'expired', 'resolved_utc_ms': s.now, 'payload_json': jsonEncode(payload)});
    final restored = await statusHistory(id);
    expect(restored, hasLength(mentioned.length + 1));
    expect(restored.take(mentioned.length).toList(), mentioned);
    expect(restored.last, allOf(containsPair('status', 'active'), containsPair('reason', 'correction')));
    await recomputeThreads(s, [id]);
    expect((await thread(id))['status'], 'active');
    expect(await statusHistory(id), restored);
  });

  test('计划不刷新进展，同卡两个事件只算一次；同逻辑日的多张卡只贡献一个间隔样本', () async {
    final id = await threads.createThread('课题实验'), card = await publish('上午完成实验。下午补齐数据。');
    for (final e in await events(card)) { await threads.linkThread(e['event_key'] as String, id); }
    final planned = await publish('下周整理图表。', 'planned');
    await threads.linkThread(await event(planned), id);
    expect(await links(id), hasLength(3));
    expect(cardProgress(await readThreadProgress(s, id)), hasLength(1));
    final another = await publish('补充了说明。');
    await threads.linkThread(await event(another), id);
    expect(cardProgress(await readThreadProgress(s, id)), hasLength(2));
    expect(progressIntervals(await readThreadProgress(s, id)), isEmpty);
  });

  test('ended 不会被新进展自动恢复，paused 会；手动恢复 active 也重置没有下文的计时', () async {
    final id = await threads.createThread('考驾照');
    await threads.setThreadStatus(id, 'ended');
    clock.advance(const Duration(days: 1));
    final one = await publish();
    await threads.linkThread(await event(one), id);
    expect((await thread(id))['status'], 'ended');
    await threads.setThreadStatus(id, 'paused');
    clock.advance(const Duration(days: 1));
    final two = await publish();
    await threads.linkThread(await event(two), id);
    expect((await thread(id))['status'], 'active');
    clock.advance(const Duration(days: 15));
    await evaluateThreads(s);
    expect((await thread(id))['status'], 'no_followup');
    await threads.setThreadStatus(id, 'active');
    await recomputeThreads(s, [id]);
    expect((await thread(id))['status'], 'active');
    expect((await checkins(id)).single['state'], 'expired');
  });

  test('回填早于当前状态的旧进展只更新统计，不把 paused 自动恢复', () async {
    final id = await threads.createThread('课题实验'), old = clock.ms;
    clock.advance(const Duration(days: 2));
    await threads.setThreadStatus(id, 'paused');
    clock.advance(const Duration(days: 1));
    final card = await publish('补记前天完成实验。', 'past', old);
    await threads.linkThread(await event(card), id);
    expect(cardProgress(await readThreadProgress(s, id)), hasLength(1));
    expect((await thread(id))['status'], 'paused');
  });

  test('改发生时间、改计划和撤销同步重算，改记录时间重新发布也按新输入时间计算', () async {
    final id = await threads.createThread('课题实验'), beforePause = clock.ms;
    clock.advance(const Duration(days: 1));
    await threads.setThreadStatus(id, 'paused');
    clock.advance(const Duration(days: 1));
    final card = await publish(), e = (await events(card)).single, corrections = CorrectionCommands(s);
    final key = e['event_key'] as String, run = e['source_run_id'] as String;
    await threads.linkThread(key, id);
    expect((await thread(id))['status'], 'active');
    final command = await corrections.overrideEventTime(card, key,
        (date: '2026-11-18', precision: 'day', startMin: null, endMin: null), expectedRevision: 1, expectedRunId: run);
    expect((await thread(id))['status'], 'paused');
    await undo.undo(command);
    expect((await thread(id))['status'], 'active');
    final planned = await corrections.overrideTense(card, key, 'planned', expectedRevision: 1, expectedRunId: run);
    expect((await thread(id))['status'], 'paused');
    await undo.undo(planned);
    expect((await thread(id))['status'], 'active');
    await cards.editInputTime(card, beforePause, expectedRevision: 1);
    await rerun(card, enqueue: false);
    expect((await thread(id))['status'], 'paused');
    await cards.editInputTime(card, clock.ms, expectedRevision: 2);
    await rerun(card, enqueue: false);
    expect((await thread(id))['status'], 'active');
  });

  test('名字别名、归档和状态可撤销；新建线仍有未撤销链接时 stale，移除链接命令后撤销新建只归档', () async {
    final id = await threads.createThread('课题实验', aliases: ['实验']), creation = await createCommand(id);
    final alias = (await s.q('SELECT * FROM thread_aliases WHERE thread_id=?', [id])).single;
    final edit = await threads.editThread(id, name: '毕业课题', addAliases: [' Ａ ', 'A'], removeAliasIds: [alias['id'] as String]);
    expect((await thread(id))['title'], '毕业课题');
    expect((await s.q('SELECT * FROM thread_aliases WHERE thread_id=?', [id])).single['alias_norm'], 'A');
    await undo.undo(edit);
    expect((await thread(id))['title'], '课题实验');
    expect((await s.q('SELECT * FROM thread_aliases WHERE thread_id=?', [id])).single, alias);
    final card = await publish(), key = await event(card), link = await threads.linkThread(key, id);
    final archive = await threads.archiveThread(id);
    expect((await thread(id))['archived_utc_ms'], s.now);
    expect(await links(id), isEmpty);
    final history = await s.q('SELECT * FROM thread_status_history WHERE thread_id=?', [id]);
    await evaluateThreads(s);
    expect(await s.q('SELECT * FROM thread_status_history WHERE thread_id=?', [id]), history);
    await undo.undo(archive);
    expect((await thread(id))['archived_utc_ms'], isNull);
    expect(await links(id), hasLength(1));
    final pause = await threads.setThreadStatus(id, 'paused', exemptNoFollowup: true);
    await undo.undo(pause);
    expect(await thread(id), allOf(containsPair('status', 'active'), containsPair('remind_exempt', 0)));
    final before = await dump();
    await expectLater(undo.undo(creation), rejected('stale'));
    expect(await dump(), before);
    final removed = await threads.unlinkThread(key, id);
    expect(await links(id), isEmpty);
    await undo.undo(removed);
    expect(await links(id), hasLength(1));
    await undo.undo(link);
    expect(await links(id), isEmpty);
    await undo.undo(creation);
    expect((await thread(id))['archived_utc_ms'], s.now);
    expect(await s.q('SELECT * FROM thread_status_history WHERE thread_id=?', [id]), isNotEmpty);
    expect(await s.q('SELECT * FROM threads WHERE archived_utc_ms IS NULL'), isEmpty);
    await expectLater(threads.linkThread(key, id), rejected('not_found'));
  });

  test('check-in 的暂停、结束、免提醒可撤销，重开同一待确认；关闭提醒设置不再生成 open', () async {
    final id = await threads.createThread('找房子');
    clock.advance(const Duration(days: 15));
    await evaluateThreads(s);
    final pending = (await checkins(id)).single;
    for (final answer in ['paused', 'ended', 'dont_remind']) {
      final command = await threads.answerCheckin(pending['id'] as String, answer);
      expect((await thread(id))['status'], answer == 'dont_remind' ? 'no_followup' : answer);
      if (answer == 'dont_remind') expect((await thread(id))['remind_exempt'], 1);
      await undo.undo(command);
      expect(await thread(id), allOf(containsPair('status', 'no_followup'), containsPair('remind_exempt', 0)));
      expect(await checkins(id), [pending]);
    }
    await s.x("INSERT INTO settings (name, value_json) VALUES ('thread_checkin', 'false')");
    await recomputeThreads(s, [id]);
    expect((await checkins(id)).single, allOf(containsPair('id', pending['id']), containsPair('state', 'expired')));
  });

  test('拒绝无效版本、对象、分类及空名字，整个命令不写库', () async {
    final id = await threads.createThread('课题实验'), card = await publish(), key = await event(card), before = await dump();
    await expectLater(threads.linkThread(key, id, expectedRevision: 2), rejected('stale'));
    await expectLater(threads.linkThread(key, id, expectedRunId: 'old'), rejected('stale'));
    await expectLater(threads.linkThread('missing', id), rejected('not_found'));
    await expectLater(threads.linkThread(key, 'missing'), rejected('not_found'));
    await expectLater(threads.linkThread(key, id, kind: 'status_change'), rejected('invalid_value'));
    await expectLater(threads.createThread(' '), rejected('empty'));
    await expectLater(threads.linkThread(key, id, fromThreadId: 'old'), rejected('stale'));
    expect(await dump(), before);
  });

  test('每日评估按设置的逻辑日只执行一次，purgeExpired 同事务收集并重算被清除卡片所属事件线', () async {
    final id = await threads.createThread('课题实验'), card = await publish();
    await threads.linkThread(await event(card), id);
    await s.x("INSERT INTO settings (name, value_json) VALUES ('day_boundary_min', '240')");
    await evaluateThreads(s);
    final evaluated = (await s.q("SELECT value_json FROM settings WHERE name='threads_evaluated_day'")).single;
    clock.advance(const Duration(minutes: 1));
    await evaluateThreads(s);
    expect((await s.q("SELECT value_json FROM settings WHERE name='threads_evaluated_day'")).single, evaluated);
    await cards.deleteCard(card);
    clock.advance(const Duration(days: 30));
    expect(await cards.purgeExpired(), 1);
    expect(await readThreadProgress(s, id), isEmpty);
    expect((await s.q('SELECT * FROM thread_status_history WHERE thread_id=? ORDER BY rowid DESC LIMIT 1', [id])).single['reason'], 'correction');
    expect(await s.q('PRAGMA foreign_key_check'), isEmpty);
  });
}
