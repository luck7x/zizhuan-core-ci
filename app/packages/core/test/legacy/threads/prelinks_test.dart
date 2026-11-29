import 'dart:convert';

import 'package:drift/native.dart';
import 'package:test/test.dart';
import 'package:timezone/data/latest.dart' as tzdata;
import 'package:zizhuan_core/legacy/extraction/src/ai/extract_v3_assets.dart';
import 'package:zizhuan_core/cards/src/cards.dart';
import 'package:zizhuan_core/legacy/threads/src/commands/threads.dart';
import 'package:zizhuan_core/legacy/extraction/src/corrections/undo.dart';
import 'package:zizhuan_core/base/src/clock.dart';
import 'package:zizhuan_core/base/src/ids.dart';
import 'package:zizhuan_core/infra/src/db/database.dart';
import 'package:zizhuan_core/legacy/extraction/src/pipeline/runner.dart';
import 'package:zizhuan_core/infra/src/db/store.dart';

import '../extraction/pipeline_test.dart' show FakeExtractor;
import 'resolution_test.dart' show FakeDecider;
import 'package:zizhuan_core/infra/src/jobs/job_queue.dart';
import 'package:zizhuan_core/infra/src/commands/command_log.dart';
import 'package:zizhuan_core/assembly/assembly.dart';

void main() {
  setUpAll(tzdata.initializeTimeZones);
  late AppDb db;
  late Store s;
  late CardCommands cards;
  late ThreadCommands threads;
  late FakeExtractor extractor;
  late FakeDecider decider;
  late Runner runner;
  setUp(() {
    db = assembledDb(NativeDatabase.memory());
    s = assembledStore(db, FakeClock(DateTime.utc(2026, 11, 18, 12).millisecondsSinceEpoch), newId: sequentialIds('prelink'));
    cards = cardCommands(s);
    threads = threadCommands(s);
    extractor = FakeExtractor();
    decider = FakeDecider();
    runner = Runner(s, extractor, extractV3Schema, threadDecider: decider);
  });
  tearDown(() => db.close());

  Future<List<Row>> events(String card) => s.q('SELECT * FROM events WHERE card_id=? ORDER BY ordinal', [card]);
  Future<List<Row>> links(String card) => s.q('SELECT l.* FROM thread_event_links l JOIN events e ON e.event_key=l.event_key WHERE e.card_id=? ORDER BY e.ordinal,l.thread_id', [card]);
  Future<List<Row>> active(String card) async => (await links(card)).where((l) => l['state'] == 'linked').toList();
  Future<Map> stored() => s.tx(() async => jsonDecode((await s.q("SELECT value_json FROM settings WHERE name='thread_prelinks'")).single['value_json'] as String) as Map);
  Future<String> dump() async {
    final tables = await s.q("SELECT name FROM sqlite_master WHERE type='table' AND name NOT LIKE 'sqlite_%' AND name NOT GLOB 'search_index*' AND name<>'search_dirty' ORDER BY name");
    return jsonEncode({for (final t in tables) t['name'] as String: await s.q('SELECT * FROM "${t['name']}" ORDER BY rowid')});
  }
  Matcher rejected(String reason) => throwsA(isA<CommandRejected>().having((e) => e.reason, 'reason', reason));

  test('写卡与 prelink 同事务；单事件发布后自动归入，撤销该归入不恢复 prelink', () async {
    final id = await threads.createThread('课题实验'), before = await dump();
    await expectLater(threads.createCardForThread('完成实验。', 'missing'), rejected('no_thread'));
    expect(await dump(), before);
    await s.x("CREATE TRIGGER fail_prelink BEFORE INSERT ON settings WHEN NEW.name='thread_prelinks' BEGIN SELECT RAISE(ABORT,'prelink failure'); END");
    final failed = await dump();
    await expectLater(threads.createCardForThread('完成实验。', id), throwsA(isNot(isA<CommandRejected>())));
    expect(await dump(), failed, reason: 'prelink 写入失败，卡片和抽取任务也全部回滚');
    await s.x('DROP TRIGGER fail_prelink');
    final input = s.now - const Duration(days: 1).inMilliseconds;
    final card = await threads.createCardForThread('完成实验。', id, tzName: 'Asia/Tokyo', dayBoundaryMin: 300, inputUtcMs: input);
    expect((await s.q('SELECT * FROM cards WHERE id=?', [card])).single,
        allOf(containsPair('input_utc_ms', input), containsPair('input_tz', 'Asia/Tokyo'), containsPair('day_boundary_min', 300)));
    expect((await stored())[card], {'threadId': id, 'revision': 1, 'state': 'waiting', 'createdUtcMs': s.now});
    expect(await readThreadPrelinks(s), [(cardId: card, threadId: id, state: 'waiting')]);
    expect(await runner.runNext(), RunResult.done);
    expect((await active(card)).single, allOf(containsPair('thread_id', id), containsPair('via', 'manual'), containsPair('kind_effective', 'progress')));
    expect(await readThreadPrelinks(s), isEmpty);
    final command = (await s.q("SELECT id FROM command_log WHERE card_id=? AND kind='linkThread'", [card])).single['id'] as String;
    await UndoCommands(s).undo(command);
    expect(await active(card), isEmpty);
    await applyThreadPrelinks(s);
    expect(await readThreadPrelinks(s), isEmpty);
    expect(await active(card), isEmpty);
  });

  test('多事件发布改为 needs_choice，选两件是一条日志、两条覆盖，一次撤销全部撤回', () async {
    final id = await threads.createThread('课题实验');
    final card = await threads.createCardForThread('完成实验。整理数据。洗了衣服。', id);
    expect(await runner.runNext(), RunResult.done);
    expect(await readThreadPrelinks(s, threadId: id), [(cardId: card, threadId: id, state: 'needs_choice')]);
    expect(await active(card), isEmpty);
    final rows = await events(card), keys = rows.take(2).map((e) => e['event_key'] as String).toList();
    final command = await threads.linkThreadMany(keys, id, expectedRevision: 1, expectedRunId: rows.first['source_run_id'] as String);
    expect(await s.q('SELECT * FROM command_log WHERE id=?', [command]), hasLength(1));
    expect(await s.q('SELECT * FROM user_overrides WHERE origin_command_id=?', [command]), hasLength(2));
    expect((await active(card)).map((l) => l['event_key']).toSet(), keys.toSet());
    expect(await readThreadPrelinks(s), isEmpty);
    await UndoCommands(s).undo(command);
    expect(await active(card), isEmpty);
    await applyThreadPrelinks(s);
    expect(await readThreadPrelinks(s), isEmpty);
  });

  test('fallback 整卡事件不应用 prelink，启动扫描仍 waiting；重新识别成功才自动归入', () async {
    final id=await threads.createThread('课题实验'),card=await threads.createCardForThread('完成实验。',id);
    extractor.script.add((_) => (error:null,raw:<String,Object?>{}));
    extractor.script.add((_) => (error:null,raw:<String,Object?>{}));
    expect(await runner.runNext(),RunResult.fallback);
    final current=(await s.q('SELECT current_run_id,analysis_state FROM cards WHERE id=?',[card])).single;
    expect(current['analysis_state'],'fallback');
    expect((await s.q('SELECT outcome FROM analysis_runs WHERE id=?',[current['current_run_id']])).single['outcome'],'fallback');
    expect(await events(card),hasLength(1));
    await applyThreadPrelinks(s);
    expect(await readThreadPrelinks(s),[(cardId:card,threadId:id,state:'waiting')]);
    expect(await active(card),isEmpty);
    expect(await s.q("SELECT * FROM command_log WHERE card_id=? AND kind='linkThread'",[card]),isEmpty);
    await cards.reanalyze(card);
    expect(await runner.runNext(),RunResult.done);
    expect((await active(card)).single,allOf(containsPair('thread_id',id),containsPair('via','manual')));
    expect(await readThreadPrelinks(s),isEmpty);
  });

  test('批量归入可替换自动归属，任一事件已手动归到别处则整批 manual_elsewhere 且库不变', () async {
    final a = await threads.createThread('目标'), b = await threads.createThread('自动'), c = await threads.createThread('手动');
    const text = '第一步完成。第二步完成。第三步完成。';
    for (final sentence in ['第一步完成。', '第二步完成。', '第三步完成。']) { decider.choices[sentence] = (threadId: b, probability: .89); }
    final card = await threads.createCardForThread(text, a);
    await runner.runNext();
    expect(await runner.runThreadsNext(), JobRunResult.done);
    final rows = await events(card), keys = rows.map((e) => e['event_key'] as String).toList();
    expect((await active(card)).every((l) => l['thread_id'] == b && l['via'] == 'decision'), isTrue);
    await threads.linkThread(keys[2], c, fromThreadId: b);
    final before = await dump();
    await expectLater(threads.linkThreadMany([keys[0], keys[2]], a, expectedRevision: 1), rejected('manual_elsewhere'));
    expect(await dump(), before);
    expect(await readThreadPrelinks(s), [(cardId: card, threadId: a, state: 'needs_choice')]);
    final command = await threads.linkThreadMany(keys.take(2).toList(), a, expectedRevision: 1);
    expect(await s.q('SELECT * FROM user_overrides WHERE origin_command_id=?', [command]), hasLength(4));
    expect((await active(card)).map((l) => l['thread_id']), [a, a, c]);
    expect(await readThreadPrelinks(s), isEmpty);
    await UndoCommands(s).undo(command);
    expect((await active(card)).map((l) => l['thread_id']), [b, b, c]);
  });

  test('编辑 revision、软删除、归档目标都会清掉失效 prelink；未发布的保留 waiting，dismiss 只移除它', () async {
    final a = await threads.createThread('A'), b = await threads.createThread('B'), c = await threads.createThread('C');
    final edited = await threads.createCardForThread('原文。', a, autoAnalyze: false);
    final deleted = await threads.createCardForThread('待删。', b, autoAnalyze: false);
    final archived = await threads.createCardForThread('待归档。', c, autoAnalyze: false);
    final waiting = await threads.createCardForThread('尚未识别。', a, autoAnalyze: false);
    expect(await readThreadPrelinks(s, threadId: a), hasLength(2));
    await cards.editCard(edited, '编辑后的原文。', expectedRevision: 1);
    await cards.deleteCard(deleted);
    await threads.archiveThread(c);
    final before = await dump();
    await expectLater(threads.createCardForThread('归档线不再接收写卡。', c), rejected('no_thread'));
    expect(await dump(), before);
    await applyThreadPrelinks(s);
    expect(await readThreadPrelinks(s), [(cardId: waiting, threadId: a, state: 'waiting')]);
    expect((await stored()).keys, isNot(contains(archived)));
    final log = await s.q('SELECT * FROM command_log ORDER BY rowid');
    await threads.dismissPrelink(waiting);
    expect(await readThreadPrelinks(s), isEmpty);
    expect(await s.q('SELECT * FROM command_log ORDER BY rowid'), log);
  });

  test('应用失败保留 prelink，不回滚分析发布；后来用户手动归到另一条线则删除 prelink、不动归属', () async {
    final a = await threads.createThread('目标'), b = await threads.createThread('后来手选');
    final card = await threads.createCardForThread('完成一件事。', a);
    await s.x("CREATE TRIGGER fail_prelink_apply BEFORE INSERT ON user_overrides WHEN NEW.target_kind='thread_link' AND NEW.thread_id='$a' BEGIN SELECT RAISE(ABORT,'apply failure'); END");
    expect(await runner.runNext(), RunResult.done);
    expect((await s.q('SELECT analysis_state FROM cards WHERE id=?', [card])).single['analysis_state'], 'done');
    expect(await readThreadPrelinks(s), [(cardId: card, threadId: a, state: 'waiting')]);
    expect(await s.q("SELECT * FROM command_log WHERE card_id=? AND kind='linkThread'", [card]), isEmpty);
    final key = (await events(card)).single['event_key'] as String;
    await threads.linkThread(key, b);
    await s.x('DROP TRIGGER fail_prelink_apply');
    final before = await active(card), log = await s.q('SELECT * FROM command_log ORDER BY rowid');
    await applyThreadPrelinks(s);
    expect(await readThreadPrelinks(s), isEmpty);
    expect(await active(card), before);
    expect(await s.q('SELECT * FROM command_log ORDER BY rowid'), log);
  });

  test('两条别名 possible，否定一条自动重排使另一条 linked；撤销也自动重排恢复两个 possible', () async {
    final a = await threads.createThread('甲', aliases: ['共同事项']), b = await threads.createThread('乙', aliases: ['共同事项']);
    final card = await cards.writeCard('共同事项有了新进展。');
    await runner.runNext();
    expect(await runner.runThreadsNext(), JobRunResult.done);
    expect((await links(card)).map((l) => l['state']), ['possible', 'possible']);
    final key = (await events(card)).single['event_key'] as String;
    final command = await threads.rejectPossible(key, a);
    expect(await s.q("SELECT * FROM processing_jobs WHERE kind='resolve_threads' AND subject_id=? AND state='queued'", [card]), hasLength(1));
    expect(await runner.runThreadsNext(), JobRunResult.done);
    expect((await active(card)).single, allOf(containsPair('thread_id', b), containsPair('via', 'alias')));
    await UndoCommands(s).undo(command);
    expect(await s.q("SELECT * FROM processing_jobs WHERE kind='resolve_threads' AND subject_id=? AND state='queued'", [card]), hasLength(1));
    expect(await runner.runThreadsNext(), JobRunResult.done);
    expect((await links(card)).map((l) => l['state']), ['possible', 'possible']);
    expect((await links(card)).map((l) => l['thread_id']).toSet(), {a, b});
    expect(decider.chooseCalls, 0);
    expect(extractor.calls, hasLength(1));
  });
}
