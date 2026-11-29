import 'package:drift/native.dart';
import 'package:test/test.dart';
import 'package:timezone/data/latest.dart' as tzdata;
import 'package:zizhuan_core/infra/src/ai/clients.dart';
import 'package:zizhuan_core/legacy/extraction/src/ai/extract_v3_assets.dart';
import 'package:zizhuan_core/cards/src/cards.dart';
import 'package:zizhuan_core/legacy/threads/src/commands/threads.dart';
import 'package:zizhuan_core/base/src/clock.dart';
import 'package:zizhuan_core/base/src/ids.dart';
import 'package:zizhuan_core/infra/src/db/database.dart';
import 'package:zizhuan_core/legacy/threads/src/domain/suggestions.dart';
import 'package:zizhuan_core/legacy/threads/src/domain/keywords.dart';
import 'package:zizhuan_core/legacy/extraction/src/pipeline/runner.dart';
import 'package:zizhuan_core/infra/src/db/store.dart';
import 'package:zizhuan_core/legacy/threads/src/pipeline/thread_context.dart';
import 'package:zizhuan_core/legacy/threads/src/pipeline/thread_jobs.dart';
import 'package:zizhuan_core/legacy/threads/src/pipeline/thread_recall.dart';

import '../extraction/pipeline_test.dart' show FakeExtractor;
import 'resolution_test.dart' show FakeDecider;
import 'package:zizhuan_core/infra/src/jobs/job_queue.dart';
import 'package:zizhuan_core/assembly/assembly.dart';

class ProbeHttp extends ModelHttp {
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
    final questions = (body as Map)['questions'] as Map;
    expect(questions, hasLength(1));
    return HttpOutcome(200, {
      'success': true,
      'result': {
        'answers': {
          'probe': {
            'choice': 'ready',
            'confidence': .99,
            'probabilities': {'ready': .99, 'other': .01},
          },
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
  late ThreadCommands threads;
  late CardCommands cards;
  late Runner runner;
  late FakeDecider decider;
  setUp(() {
    db = assembledDb(NativeDatabase.memory());
    clock = FakeClock(DateTime.utc(2026, 11, 19, 12).millisecondsSinceEpoch);
    s = assembledStore(db, clock, newId: sequentialIds('recall'));
    threads = ThreadCommands(s);
    cards = cardCommands(s);
    decider = FakeDecider();
    runner = Runner(
      s,
      FakeExtractor(),
      extractV3Schema,
      threadDecider: decider,
    );
  });
  tearDown(() => db.close());
  Future<String> publish(String text) async {
    final id = await cards.writeCard(text);
    expect(await runner.runNext(), RunResult.done);
    return id;
  }

  Future<String> key(String card) async =>
      (await s.q('SELECT event_key FROM events WHERE card_id=?', [
            card,
          ])).single['event_key']
          as String;
  Future<void> others() async {
    for (var i = 0; i < 16; i++) {
      clock.advance(const Duration(minutes: 1));
      await threads.createThread('无关事项$i');
    }
  }

  test('原16主题合成召回夹具：最新主题15仍在候选，固定clef响应仍选对', () async {
    final ids = <String>[];
    for (var i = 0; i < 16; i++) {
      ids.add(await threads.createThread('主题$i'));
    }
    final card = await publish('有新的工作进展。');
    decider.choices['有新的工作进展。'] = (threadId: ids.last, probability: .9);
    expect(await runner.runThreadsNext(), JobRunResult.done);
    expect(decider.candidateLists.single, contains(ids.last));
    expect(
      (await s.q(
        "SELECT thread_id FROM thread_event_links WHERE event_key=? AND state='linked'",
        [await key(card)],
      )).single['thread_id'],
      ids.last,
    );
    print(
      '[recall comparison] original 16-topic fixture: old configured vector=true; BM25 union recent=true; fixed clef=true',
    );
  });
  test('无词重合的旧找工作近期有活动：BM25无命中但最近5条召回，clef选对且不等待不重排', () async {
    final target = await threads.createThread('找工作');
    await others();
    final previous = await publish('整理职业经历。');
    await threads.linkThread(await key(previous), target);
    await runner.runThreadsNext();
    decider.candidateLists.clear();
    final card = await publish('今天面了一家公司。');
    decider.choices['今天面了一家公司。'] = (threadId: target, probability: .93);
    expect(await runner.runThreadsNext(), JobRunResult.done);
    expect(decider.candidateLists.single, contains(target));
    expect(decider.candidateLists.single.length, lessThanOrEqualTo(15));
    expect(
      (await s.q(
        "SELECT thread_id FROM thread_event_links WHERE event_key=? AND state='linked'",
        [await key(card)],
      )).single['thread_id'],
      target,
    );
    expect(await runner.runThreadsNext(), isNull);
    print(
      '[recall comparison] no lexical overlap + recently active: recalled=true; clef=true; old synthetic vector fixture=recall15/selected target',
    );
  });
  test('无词重合且非最近5条的旧找工作会漏召回，如实保留none，不承诺不降', () async {
    final target = await threads.createThread('找工作');
    await others();
    final card = await publish('今天面了一家公司。');
    decider.choices['今天面了一家公司。'] = (threadId: target, probability: .93);
    expect(await runner.runThreadsNext(), JobRunResult.done);
    expect(decider.candidateLists.single, isNot(contains(target)));
    expect(
      await s.q('SELECT * FROM thread_event_links WHERE event_key=?', [
        await key(card),
      ]),
      isEmpty,
    );
    print(
      '[recall comparison] no lexical overlap + dormant: recalled=false; clef cannot select missing option; old configured synthetic vector would recall target',
    );
  });
  test('BM25命中旧线文档，拒绝先于top候选截取，候选去重不超过15', () async {
    final target = await threads.createThread('云台仪器校准');
    await others();
    final card = await publish('云台测试完成。'),
        context = (await readThreadContext(s, card))!;
    final recall = await recallThreadCandidates(s, context, {}, {});
    final options = recall[await key(card)]!;
    expect(options.map((t) => t.id), contains(target));
    expect(options.map((t) => t.id).toSet(), hasLength(options.length));
    expect(options.length, lessThanOrEqualTo(15));
    final excluded = await recallThreadCandidates(s, context, {}, {
      '$target|${await key(card)}',
    });
    expect(excluded.values.single.map((t) => t.id), isNot(contains(target)));
  });
  test('关键词近邻Jaccard阈值0.10且总对数上限200，常见词不能自行构簇', () {
    final members = [
      for (var i = 0; i < 200; i++)
        SuggestionMember(
          'e$i',
          'c$i',
          '2026-11-${i % 2 + 10}',
          '雅思英语训练$i',
          '雅思备考',
        ),
    ];
    expect(suggestionNeighbours(members).length, lessThanOrEqualTo(200));
    expect(
      keywordSimilarity(matterKeywords('今天开始准备'), matterKeywords('昨天准备完成')),
      0,
    );
    expect(
      suggestionNeighbours([
        SuggestionMember('a', 'a', 'd', '找房子', '看房'),
        SuggestionMember('b', 'b', 'e', '写论文', '科研'),
      ]),
      isEmpty,
    );
  });
  test('设置页最小clef连通性检查，空凭据零请求', () async {
    final http = ProbeHttp();
    addTearDown(http.close);
    expect(
      (await CloudflareAi(http, account: 'a', token: '').testConnection()).$1,
      isFalse,
    );
    expect(http.calls, 0);
    expect(
      (await CloudflareAi(http, account: 'a', token: 't').testConnection()).$1,
      isTrue,
    );
    expect(http.calls, 1);
    expect(
      await s.q("SELECT name FROM sqlite_master WHERE name='embeddings'"),
      isEmpty,
    ); // 迁移后没有旧表。
    expect(await wakeThreadResolutions(s), 0);
  });
}
