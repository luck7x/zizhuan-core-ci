import 'dart:convert';

import 'package:drift/native.dart';
import 'package:test/test.dart';
import 'package:timezone/data/latest.dart' as tzdata;
import 'package:zizhuan_core/infra/src/ai/clients.dart';
import 'package:zizhuan_core/legacy/extraction/src/ai/extract_v3_assets.dart';
import 'package:zizhuan_core/legacy/threads/src/ai/suggestion_decider.dart';
import 'package:zizhuan_core/cards/src/cards.dart';
import 'package:zizhuan_core/legacy/threads/src/commands/threads.dart';
import 'package:zizhuan_core/legacy/extraction/src/corrections/undo.dart';
import 'package:zizhuan_core/base/src/clock.dart';
import 'package:zizhuan_core/base/src/ids.dart';
import 'package:zizhuan_core/infra/src/db/database.dart';
import 'package:zizhuan_core/legacy/threads/src/domain/suggestions.dart';
import 'package:zizhuan_core/legacy/extraction/src/pipeline/runner.dart';
import 'package:zizhuan_core/infra/src/db/store.dart';
import 'package:zizhuan_core/legacy/threads/src/pipeline/suggestion_runner.dart'
    show suggestionPool;

import '../extraction/pipeline_test.dart' show FakeExtractor, fakeV3;
import 'package:zizhuan_core/infra/src/jobs/job_queue.dart';
import 'package:zizhuan_core/infra/src/ai/decision.dart';
import 'package:zizhuan_core/assembly/assembly.dart';

class FakeSuggestions implements SuggestionDecider {
  int calls = 0, pairRequests = 1;
  double Function(SuggestionPair)? pairProbability;
  @override
  Future<List<double>> pairs(
    List<SuggestionPair> pairs, {
    required BeforeDecisionRequest beforeRequest,
  }) async {
    for (var i = 0; i < pairRequests; i++) {
      await beforeRequest();
      calls++;
    }
    return [for (final pair in pairs) pairProbability?.call(pair) ?? .94];
  }

  @override
  Future<List<double>> coherent(
    List<List<String>> groups, {
    required BeforeDecisionRequest beforeRequest,
  }) async {
    await beforeRequest();
    calls++;
    return List.filled(groups.length, .95);
  }
}

class NoulHttp extends ModelHttp {
  int calls = 0;
  @override
  Future<HttpOutcome> postJson(
    Uri uri,
    String bearer,
    Object body, {
    Duration total = const Duration(seconds: 30),
    Map<String, String> headers = const {},
  }) async {
    calls++;
    expect(uri.path, endsWith('/@cf/cloudflare/clef'));
    expect(bearer, 'token');
    final data = body as Map, questions = data['questions'] as Map;
    expect(questions.length, lessThanOrEqualTo(20));
    expect(data['state'], contains('entries'));
    for (final value in questions.values) {
      final q = value as Map;
      expect(q['type'], 'noul');
      expect(q['instructions'], contains('`entries['));
      expect(
        q['instructions'] as String,
        isNot(matches(RegExp(r'[\u4e00-\u9fff]'))),
      );
    }
    return HttpOutcome(200, {
      'success': true,
      'errors': [],
      'result': {
        'answers': {
          for (final key in questions.keys) key: {'noul': .93},
        },
      },
    }, Duration.zero);
  }
}

void main() {
  setUpAll(tzdata.initializeTimeZones);
  late AppDb db;
  late Store s;
  late FakeClock clock;
  late CardCommands cards;
  late ThreadCommands threads;
  late FakeExtractor fx;
  late FakeSuggestions decider;
  late Runner runner;
  setUp(() {
    db = assembledDb(NativeDatabase.memory());
    clock = FakeClock(DateTime.utc(2026, 11, 18, 12).millisecondsSinceEpoch);
    s = assembledStore(db, clock, newId: sequentialIds('suggest'));
    cards = cardCommands(s);
    threads = ThreadCommands(s);
    fx = FakeExtractor();
    decider = FakeSuggestions();
    runner = Runner(s, fx, extractV3Schema, suggestionDecider: decider);
  });
  tearDown(() => db.close());
  Future<String> publish(String summary, int days) async {
    final id = await cards.writeCard(
      '$summary。',
      inputUtcMs: s.now - Duration(days: days).inMilliseconds,
    );
    fx.script.add((text) {
      final raw = fakeV3(text), event = (raw['events'] as List).single as Map;
      event['summary'] = summary;
      event['self_project_hint'] = 'possible';
      return (error: null, raw: raw);
    });
    expect(await runner.runNext(), RunResult.done);
    return id;
  }

  Future<List<String>> pool({
    int count = 3,
    bool sameDay = false,
    String prefix = '准备雅思',
  }) async {
    final result = <String>[];
    for (var i = 0; i < count; i++) {
      result.add(
        await publish(
          '$prefix${['背单词', '做听力', '报名考位', '练口语'][i % 4]}',
          sameDay ? 1 : i % 2 + 1,
        ),
      );
    }
    return result;
  }

  Future<JobRunResult?> suggest() async {
    await enqueueDailySuggestion(s);
    return runner.runSuggestionsNext();
  }

  Future<List<Row>> suggestions() =>
      s.q('SELECT * FROM thread_suggestions ORDER BY rowid');
  Future<Row> only() async => (await suggestions()).single;

  test('三卡跨两日生成唯一 open，成员、公共名字、签名、关键词快照和日期胶囊正确', () async {
    final ids = await pool();
    expect(await suggest(), JobRunResult.done);
    final row = await only(), open = (await readOpenSuggestion(s))!;
    expect(row['state'], 'open');
    expect(row['title'], '准备雅思');
    expect(row['signature'], suggestionSignature(ids));
    expect(
      (jsonDecode(row['member_card_ids_json'] as String) as List).toSet(),
      ids.toSet(),
    );
    expect(jsonDecode(row['member_event_keys_json'] as String), hasLength(3));
    expect(row, isNot(contains('centroid')));
    expect(open.cards, 3);
    expect(open.days, 2);
    expect(open.dates, ['2026-11-16', '2026-11-17']);
    expect(decider.calls, 2);
  });

  test('两张卡或三卡同一天均不建议，也不消耗 clef 调用', () async {
    final old = await pool(count: 2);
    expect(await suggest(), JobRunResult.done);
    expect(await suggestions(), isEmpty);
    for (final id in old) {
      await cards.deleteCard(id);
    }
    clock.advance(const Duration(days: 1));
    await pool(sameDay: true);
    expect(await suggest(), JobRunResult.done);
    expect(await suggestions(), isEmpty);
    expect(decider.calls, 0);
  });

  test('超过200个可用候选时按记录时间从新到旧稳定截取最新200个事件', () async {
    final cardsByTime = <String>[];
    for (var i = 0; i < 21; i++) {
      final text = [for (var j = 0; j < 10; j++) '雅思练习$i第$j项完成。'].join();
      final card = await cards.writeCard(
        text,
        inputUtcMs: s.now - Duration(minutes: 21 - i).inMilliseconds,
      );
      cardsByTime.add(card);
      fx.script.add((content) {
        final raw = fakeV3(content);
        for (final e in (raw['events'] as List).cast<Map>()) {
          e['self_project_hint'] = 'possible';
        }
        return (error: null, raw: raw);
      });
      expect(await runner.runNext(), RunResult.done);
    }
    expect((await s.q('SELECT COUNT(*) AS n FROM events')).single['n'], 210);
    final pool = await suggestionPool(s, day: '2026-11-18');
    final expected = (await s.q(
      'SELECT e.event_key FROM events e JOIN cards c ON c.id=e.card_id ORDER BY c.input_utc_ms DESC,c.id,e.ordinal,e.event_key LIMIT 200',
    )).map((e) => e['event_key'] as String).toList();
    expect(pool, hasLength(200));
    expect(pool.map((m) => m.eventKey).toList(), expected);
    expect(pool.map((m) => m.cardId), isNot(contains(cardsByTime.first)));
    expect(pool.first.cardId, cardsByTime.last);
    expect(
      (await suggestionPool(
        s,
        day: '2026-11-18',
      )).map((m) => m.eventKey).toList(),
      expected,
    );
  });

  test('20次调用耗尽后不足以完成整簇判断，本轮不写任何建议或半成品', () async {
    await pool();
    decider.pairRequests = 20;
    expect(await suggest(), JobRunResult.done);
    expect(decider.calls, 20);
    expect(await suggestions(), isEmpty);
    expect(
      (await s.q("SELECT * FROM processing_jobs WHERE kind='suggest_threads'"))
          .single,
      allOf(
        containsPair('state', 'done'),
        containsPair('last_error_class', 'budget'),
      ),
    );
    expect(
      (await s.q(
        "SELECT value_json FROM settings WHERE name='clef_requests:2026-11-18'",
      )).single['value_json'],
      '20',
    );
  });

  test('拒绝后成员事件重叠仍冷却30天；31天后同签名可再建议', () async {
    final ids = await pool();
    await suggest();
    final first = await only();
    await threads.rejectSuggestion(first['id'] as String);
    clock.advance(const Duration(days: 1));
    expect(await suggest(), JobRunResult.done);
    expect(await readOpenSuggestion(s), isNull);
    expect(await suggestions(), hasLength(1));
    clock.advance(const Duration(days: 30));
    expect(await suggest(), JobRunResult.done);
    expect(await suggestions(), hasLength(2));
    final next = (await suggestions()).last;
    expect(next['state'], 'open');
    expect(next['signature'], suggestionSignature(ids));
  });

  test('成员卡片完全不重叠时，clef 确认同义仍冷却', () async {
    final old = await pool();
    await suggest();
    await threads.rejectSuggestion((await only())['id'] as String);
    for (final id in old) {
      await cards.deleteCard(id);
    }
    clock.advance(const Duration(days: 1));
    final fresh = await pool(prefix: '雅思学习');
    expect(old.toSet().intersection(fresh.toSet()), isEmpty);
    await suggest();
    expect(await readOpenSuggestion(s), isNull);
    expect(await suggestions(), hasLength(1));
  });

  test('同逻辑日只排一次，已有 open 时下一日也不再调用或生成第二条', () async {
    await pool();
    final first = await enqueueDailySuggestion(s),
        second = await enqueueDailySuggestion(s);
    expect(first, second);
    await runner.runSuggestionsNext();
    final open = await readOpenSuggestion(s);
    clock.ms = DateTime.utc(2026, 11, 18, 19, 30).millisecondsSinceEpoch;
    expect(await enqueueDailySuggestion(s), first);
    clock.advance(const Duration(minutes: 31));
    await enqueueDailySuggestion(s);
    await runner.runSuggestionsNext();
    expect(await suggestions(), hasLength(1));
    final same = (await readOpenSuggestion(s))!;
    expect(
      [same.id, same.title, same.cards, same.days, same.dates],
      [open!.id, open.title, open.cards, open.days, open.dates],
    );
    expect(decider.calls, 2);
  });

  test('无凭据等待不调用，保存凭据后现有唤醒入口可完成建议', () async {
    await pool();
    await enqueueDailySuggestion(s);
    final offline = Runner(s, fx, extractV3Schema);
    expect(await offline.runSuggestionsNext(), JobRunResult.waiting);
    expect(decider.calls, 0);
    expect(await runner.wakeThreads(), 1);
    expect(await runner.runSuggestionsNext(), JobRunResult.done);
    expect(await readOpenSuggestion(s), isNotNull);
  });

  test('凭据等待超过60天后，按执行时逻辑日取候选，不推荐原任务日期的过期卡片', () async {
    final old = await pool();
    await enqueueDailySuggestion(s);
    expect(
      await Runner(s, fx, extractV3Schema).runSuggestionsNext(),
      JobRunResult.waiting,
    );
    clock.advance(const Duration(days: 61));
    final fresh = await pool(prefix: '准备雅思新计划');
    expect(await runner.wakeThreads(), 1);
    expect(await runner.runSuggestionsNext(), JobRunResult.done);
    final row = await only(),
        members = (jsonDecode(row['member_card_ids_json'] as String) as List)
            .cast<String>()
            .toSet();
    expect(members, fresh.toSet());
    expect(members.intersection(old.toSet()), isEmpty);
  });

  test('accept 一条命令建线并手动归入全部成员；撤销归档线、撤回全部链接并重开，reject 也可撤销', () async {
    final ids = await pool();
    await suggest();
    final suggestion = (await readOpenSuggestion(s))!;
    final command = await threads.acceptSuggestion(
      suggestion.id,
      title: '备考雅思',
    );
    expect((await only())['state'], 'accepted');
    expect(await readOpenSuggestion(s), isNull);
    final thread = (await s.q("SELECT * FROM threads WHERE title='备考雅思'"))
        .single;
    expect(
      await s.q("SELECT * FROM user_overrides WHERE origin_command_id=?", [
        command,
      ]),
      hasLength(3),
    );
    expect(
      await s.q(
        "SELECT * FROM thread_event_links WHERE thread_id=? AND state='linked' AND via='manual'",
        [thread['id']],
      ),
      hasLength(3),
    );
    expect(
      (await s.q('SELECT args_json FROM command_log WHERE id=?', [
            command,
          ])).single['args_json']
          as String,
      isNot(contains('备考雅思')),
    );
    await UndoCommands(s).undo(command);
    expect((await only())['state'], 'open');
    expect(
      (await s.q('SELECT archived_utc_ms FROM threads WHERE id=?', [
        thread['id'],
      ])).single['archived_utc_ms'],
      isNotNull,
    );
    expect(
      await s.q(
        "SELECT * FROM thread_event_links WHERE thread_id=? AND state='linked'",
        [thread['id']],
      ),
      isEmpty,
    );
    expect((await readOpenSuggestion(s))!.cards, ids.length);
    final reject = await threads.rejectSuggestion(suggestion.id);
    expect(await readOpenSuggestion(s), isNull);
    await UndoCommands(s).undo(reject);
    expect((await only())['state'], 'open');
  });

  test('accept 跳过已编辑、已删除和后来手动归到别处的成员，只归入仍成立的成员', () async {
    final ids = await pool(count: 4);
    await suggest();
    final id = (await only())['id'] as String;
    clock.advance(const Duration(minutes: 1));
    await cards.editCard(ids[0], '改了原文。', expectedRevision: 1);
    await runner.runNext();
    await cards.deleteCard(ids[1]);
    final other = await threads.createThread('后来手动选择');
    final key =
        (await s.q('SELECT event_key FROM events WHERE card_id=?', [
              ids[2],
            ])).single['event_key']
            as String;
    await threads.linkThread(key, other);
    await threads.acceptSuggestion(id);
    final target = (await s.q("SELECT * FROM threads WHERE title='准备雅思'"))
        .single['id'];
    expect(
      (await s.q(
        "SELECT e.card_id FROM thread_event_links l JOIN events e ON e.event_key=l.event_key WHERE l.thread_id=? AND l.state='linked'",
        [target],
      )).single['card_id'],
      ids[3],
    );
    expect(
      (await s.q(
        "SELECT thread_id FROM thread_event_links WHERE event_key=? AND state='linked'",
        [key],
      )).single['thread_id'],
      other,
    );
  });

  test('同义改写后台clef确认冷却，结果缓存供即时提示；撤销拒绝立即恢复', () async {
    final old = await pool(prefix: '准备雅思');
    await suggest();
    final reject = await threads.rejectSuggestion(
      (await only())['id'] as String,
    );
    for (final id in old) {
      await cards.deleteCard(id);
    }
    clock.advance(const Duration(days: 1));
    await pool(prefix: '英语考试复习');
    await suggest();
    expect(await readOpenSuggestion(s), isNull);
    expect(await readInstantThreadHints(s), isEmpty);
    final calls = decider.calls;
    await readInstantThreadHints(s);
    expect(decider.calls, calls);
    await UndoCommands(s).undo(reject);
    expect(await readInstantThreadHints(s), hasLength(3));
  });
  test('同卡不同事项不按卡片重合冷却，关键词仅召回由clef否定同事项后可建议', () async {
    for (var i = 0; i < 3; i++) {
      final id = await cards.writeCard(
        '准备雅思第$i项训练。吉他第$i项练习。',
        inputUtcMs: s.now - Duration(days: i % 2 + 1).inMilliseconds,
      );
      fx.script.add((text) {
        final raw = fakeV3(text);
        for (final e in (raw['events'] as List).cast<Map>()) {
          e['summary'] = e['segment'] == 0 ? '准备雅思' : '吉他练习';
          e['self_project_hint'] = e['segment'] == 0 ? 'possible' : 'none';
        }
        return (error: null, raw: raw);
      });
      expect(await runner.runNext(), RunResult.done);
      expect(
        await s.q('SELECT * FROM events WHERE card_id=?', [id]),
        hasLength(2),
      );
    }
    await suggest();
    await threads.rejectSuggestion((await only())['id'] as String);
    await s.x(
      "UPDATE events SET self_project_hint=CASE WHEN ordinal=1 THEN 'possible' ELSE 'none' END",
    );
    decider.pairProbability = (pair) => pair.b.contains('雅思') ? .1 : .94;
    clock.advance(const Duration(days: 1));
    await suggest();
    expect((await readOpenSuggestion(s))!.title, '吉他练习');
  });

  test('clef noul 两两及整簇请求用英文路径和 state，每批最多20题，按实际请求调用预算钩子', () async {
    final http = NoulHttp();
    addTearDown(http.close);
    final decider = ClefSuggestionDecider(
      CloudflareAi(http, account: 'account', token: 'token'),
    );
    var requests = 0;
    Future<void> before() async {
      requests++;
    }

    expect(
      await decider.pairs([
        for (var i = 0; i < 21; i++) (a: '背雅思单词$i', b: '做雅思听力$i'),
      ], beforeRequest: before),
      List.filled(21, .93),
    );
    expect(
      await decider.coherent([
        ['背单词', '做听力', '报名'],
      ], beforeRequest: before),
      [.93],
    );
    expect(http.calls, 3);
    expect(requests, 3);
  });
}
