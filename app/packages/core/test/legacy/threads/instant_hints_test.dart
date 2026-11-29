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
import 'package:zizhuan_core/legacy/threads/src/pipeline/instant_thread_hints.dart'
    show instantThreadTitle;

import '../extraction/pipeline_test.dart' show FakeExtractor, fakeV3;
import 'suggestions_test.dart' show FakeSuggestions;
import 'package:zizhuan_core/infra/src/jobs/job_queue.dart';
import 'package:zizhuan_core/infra/src/commands/command_log.dart';
import 'package:zizhuan_core/assembly/assembly.dart';

void main() {
  test('即时标题取至少两字的首分句，过短退回完整摘要，去首尾标点后最多十二字', () {
    for (final separator in ['，', ',', '、', '；', ';', '：', ':']) {
      expect(instantThreadTitle('“找实习$separator争取年内完成。”'), '找实习');
    }
    expect(instantThreadTitle('啊，找实习'), '啊，找实习');
    expect(instantThreadTitle('，找实习'), '找实习');
    expect(instantThreadTitle('准备雅思听说读写各项训练计划，争取完成'), '准备雅思听说读写各项训练');
    expect(instantThreadTitle('“准备雅思听说读写各项训练计划！”'), '准备雅思听说读写各项训练');
  });
  setUpAll(tzdata.initializeTimeZones);
  late AppDb db;
  late Store s;
  late FakeClock clock;
  late CardCommands cards;
  late ThreadCommands threads;
  late UndoCommands undo;
  late FakeExtractor extractor;
  late Runner runner;
  setUp(() {
    db = assembledDb(NativeDatabase.memory());
    clock = FakeClock(DateTime.utc(2026, 11, 19, 12).millisecondsSinceEpoch);
    s = assembledStore(db, clock, newId: sequentialIds('instant'));
    cards = cardCommands(s);
    threads = ThreadCommands(s);
    undo = UndoCommands(s);
    extractor = FakeExtractor();
    runner = Runner(
      s,
      extractor,
      extractV3Schema,
      suggestionDecider: FakeSuggestions(),
    );
  });
  tearDown(() => db.close());

  Future<String> publish({
    String text = '准备雅思背单词。',
    int days = 0,
    bool multiple = false,
  }) async {
    final card = await cards.writeCard(
      text,
      inputUtcMs: s.now - Duration(days: days).inMilliseconds,
    );
    extractor.script.add((content) {
      final raw = fakeV3(content), events = (raw['events'] as List).cast<Map>();
      for (var i = 0; i < events.length; i++) {
        events[i]['self_project_hint'] = multiple && i == 2
            ? 'none'
            : 'possible';
        events[i]['tense'] = i == 1 ? 'planned' : 'ongoing';
        events[i]['summary'] = i == 0 ? '“准备雅思听说读写各项训练计划！”' : '打算明年考研';
      }
      return (error: null, raw: raw);
    });
    expect(await runner.runNext(), RunResult.done);
    return card;
  }

  Future<List<Row>> events(String card) =>
      s.q('SELECT * FROM events WHERE card_id=? ORDER BY ordinal', [card]);
  Future<String> key(String card) async =>
      (await events(card)).first['event_key'] as String;
  Future<void> pool() async {
    for (var i = 0; i < 3; i++) {
      await publish(text: '准备雅思第$i项练习。', days: i % 2);
    }
  }

  Future<void> suggest() async {
    await enqueueDailySuggestion(s);
    expect(await runner.runSuggestionsNext(), JobRunResult.done);
  }

  test('即时候选返回独立事项与计划，清理名字；排除已归属、hint=none，汇总限最近七个归属日', () async {
    final card = await publish(text: '准备雅思。打算明年考研。今天吃饭。', multiple: true);
    final hints = await readInstantThreadHints(s, cardId: card);
    expect(hints, hasLength(2));
    expect(hints.first.title, '准备雅思听说读写各项训练');
    expect(hints.last.title, '打算明年考研');
    expect(hints.first.revision, 1);
    expect(hints.first.runId, (await events(card)).first['source_run_id']);
    final thread = await threads.createThread('雅思');
    await threads.linkThread(hints.first.eventKey, thread);
    expect(
      (await readInstantThreadHints(s, cardId: card)).map((h) => h.eventKey),
      [hints.last.eventKey],
    );
    await s.x(
      "UPDATE thread_event_links SET state='possible' WHERE event_key=?",
      [hints.first.eventKey],
    );
    expect(await readInstantThreadHints(s, cardId: card), hasLength(1));
    final old = await publish(days: 7);
    expect(
      (await readInstantThreadHints(s)).map((h) => h.cardId),
      isNot(contains(old)),
    );
    expect(await readInstantThreadHints(s, cardId: old), hasLength(1));
    await cards.deleteCard(old);
    expect(await readInstantThreadHints(s, cardId: old), isEmpty);
    await cards.editCard(card, '修改后的原文。', expectedRevision: 1);
    expect(await readInstantThreadHints(s, cardId: card), isEmpty);
  });

  test('接受即时提示一条命令建线并人工归入，一次撤销归档新线并撤回链接', () async {
    final card = await publish(), event = await key(card);
    final command = await threads.acceptInstantHint(
      event,
      title: '备考雅思',
      expectedRevision: 1,
      expectedRunId: (await events(card)).first['source_run_id'] as String,
    );
    final thread = (await s.q("SELECT * FROM threads WHERE title='备考雅思'"))
        .single;
    expect(
      (await s.q('SELECT kind FROM command_log')).single['kind'],
      'acceptInstantHint',
    );
    expect(
      (await s.q("SELECT * FROM thread_event_links WHERE state='linked'"))
          .single,
      allOf(
        containsPair('thread_id', thread['id']),
        containsPair('via', 'manual'),
      ),
    );
    expect(await readInstantThreadHints(s, cardId: card), isEmpty);
    expect(await s.q('SELECT * FROM thread_suggestions'), isEmpty);
    await undo.undo(command);
    expect(
      (await s.q('SELECT archived_utc_ms FROM threads WHERE id=?', [
        thread['id'],
      ])).single['archived_utc_ms'],
      s.now,
    );
    expect(
      await s.q("SELECT * FROM thread_event_links WHERE state='linked'"),
      isEmpty,
    );
    expect(await readInstantThreadHints(s, cardId: card), hasLength(1));
  });

  test('同名规范化后复用已有线，撤销只撤链接；版本过期及后来人工归入别处时原子拒绝', () async {
    final thread = await threads.createThread('Ａ计划'),
        card = await publish(),
        event = await key(card);
    final rejected = isA<CommandRejected>().having(
      (e) => e.reason,
      'reason',
      'stale',
    );
    await expectLater(
      threads.acceptInstantHint(event, title: 'A计划', expectedRevision: 2),
      throwsA(rejected),
    );
    await expectLater(
      threads.acceptInstantHint(
        event,
        title: 'A计划',
        expectedRevision: 1,
        expectedRunId: 'old',
      ),
      throwsA(rejected),
    );
    final command = await threads.acceptInstantHint(
      event,
      title: ' A计划 ',
      expectedRevision: 1,
    );
    expect(await s.q('SELECT * FROM threads'), hasLength(1));
    expect(
      (await s.q(
        "SELECT thread_id FROM thread_event_links WHERE state='linked'",
      )).single['thread_id'],
      thread,
    );
    await undo.undo(command);
    expect(
      (await s.q('SELECT archived_utc_ms FROM threads WHERE id=?', [
        thread,
      ])).single['archived_utc_ms'],
      isNull,
    );
    expect(
      await s.q("SELECT * FROM thread_event_links WHERE state='linked'"),
      isEmpty,
    );
    final other = await threads.createThread('后来手动归入');
    await threads.linkThread(event, other);
    final before = await s.q('SELECT * FROM command_log');
    await expectLater(
      threads.acceptInstantHint(event, title: 'A计划', expectedRevision: 1),
      throwsA(
        isA<CommandRejected>().having(
          (e) => e.reason,
          'reason',
          'linked_elsewhere',
        ),
      ),
    );
    expect(await s.q('SELECT * FROM command_log'), before);
    expect(
      (await s.q(
        "SELECT thread_id FROM thread_event_links WHERE state='linked'",
      )).single['thread_id'],
      other,
    );
  });

  test('不用即时提示冷却三十天，三十一天后恢复；撤销立即恢复，不屏蔽同卡其它独立事项', () async {
    final card = await publish(text: '准备雅思。打算明年考研。'), event = await key(card);
    final command = await threads.dismissInstantHint(event);
    expect(await readInstantThreadHints(s, cardId: card), hasLength(1));
    expect(
      (await s.q(
        "SELECT * FROM rejection_rules WHERE kind='new_thread' AND revoked_utc_ms IS NULL",
      )).single['expires_utc_ms'],
      s.now + const Duration(days: 30).inMilliseconds,
    );
    await undo.undo(command);
    expect(await readInstantThreadHints(s, cardId: card), hasLength(2));
    await threads.dismissInstantHint(event);
    clock.advance(const Duration(days: 30));
    expect(await readInstantThreadHints(s, cardId: card), hasLength(1));
    clock.advance(const Duration(days: 1));
    expect(await readInstantThreadHints(s, cardId: card), hasLength(2));
  });

  test('T3b已有open不占即时提示；拒绝其成员后即时提示冷却，撤销恢复', () async {
    await pool();
    await suggest();
    expect(await readInstantThreadHints(s), hasLength(3));
    final suggestion = (await readOpenSuggestion(s))!;
    final command = await threads.rejectSuggestion(suggestion.id);
    expect(await readInstantThreadHints(s), isEmpty);
    expect(
      await s.q(
        "SELECT * FROM rejection_rules WHERE kind='new_thread' AND revoked_utc_ms IS NULL",
      ),
      hasLength(3),
    );
    await undo.undo(command);
    expect(await readInstantThreadHints(s), hasLength(3));
    expect((await readOpenSuggestion(s))!.id, suggestion.id);
  });

  test('即时不用的事项阻止T3b生成同簇建议，撤销后下一逻辑日可建议', () async {
    await pool();
    final hints = await readInstantThreadHints(s), event = hints.first.eventKey;
    final command = await threads.dismissInstantHint(event);
    await suggest();
    expect(await readOpenSuggestion(s), isNull);
    expect(await s.q('SELECT * FROM thread_suggestions'), isEmpty);
    final args = jsonDecode(
      (await s.q('SELECT args_json FROM command_log WHERE id=?', [
            command,
          ])).single['args_json']
          as String,
    ) as Map;
    expect((args['newThreadCooldown'] as Map)['events'], [event]);
    await undo.undo(command);
    clock.advance(const Duration(days: 1));
    await suggest();
    expect((await readOpenSuggestion(s))!.cards, 3);
  });
}
