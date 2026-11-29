import 'dart:async';
import 'dart:convert';

import 'package:drift/native.dart';
import 'package:test/test.dart';
import 'package:timezone/data/latest.dart' as tzdata;
import 'package:zizhuan_core/infra/src/ai/envelope.dart';
import 'package:zizhuan_core/infra/src/ai/clients.dart';
import 'package:zizhuan_core/legacy/extraction/src/ai/extract_v3_assets.dart';
import 'package:zizhuan_core/legacy/threads/src/ai/thread_decider.dart';
import 'package:zizhuan_core/cards/src/cards.dart';
import 'package:zizhuan_core/legacy/threads/src/commands/threads.dart';
import 'package:zizhuan_core/legacy/extraction/src/corrections/undo.dart';
import 'package:zizhuan_core/base/src/clock.dart';
import 'package:zizhuan_core/base/src/ids.dart';
import 'package:zizhuan_core/infra/src/db/database.dart';
import 'package:zizhuan_core/legacy/extraction/src/pipeline/runner.dart';
import 'package:zizhuan_core/infra/src/db/store.dart';
import 'package:zizhuan_core/legacy/threads/src/pipeline/thread_context.dart';
import 'package:zizhuan_core/legacy/threads/src/pipeline/thread_jobs.dart';
import 'package:zizhuan_core/legacy/extraction/src/projection/rebuild.dart';

import '../extraction/pipeline_test.dart' show FakeExtractor;
import 'package:zizhuan_core/infra/src/jobs/job_queue.dart';
import 'package:zizhuan_core/infra/src/ai/decision.dart';
import 'package:zizhuan_core/assembly/assembly.dart';

ThreadClassification kind(
  String value, {
  double confidence = .79,
  String? status,
}) => (
  kind: value,
  probability: .9,
  confidence: confidence,
  targetStatus: status,
  statusProbability: status == null ? null : .91,
);

class NoRequestHttp extends ModelHttp {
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
    return HttpOutcome(401, {}, Duration.zero);
  }
}

class FakeDecider implements ThreadDecider {
  final choices = <String, ThreadChoice>{};
  final kinds = <String, ThreadClassification>{};
  final selected = <String>[];
  final classified = <String>[];
  final candidateLists = <List<String>>[];
  int chooseCalls = 0, classifyCalls = 0;
  ProviderErrorKind? error;
  Future<void> Function()? afterChoose;
  @override
  Future<Map<String, ThreadChoice>> choose(
    List<ThreadChoiceQuestion> questions, {
    required BeforeDecisionRequest beforeRequest,
  }) async {
    await beforeRequest();
    chooseCalls++;
    selected.addAll(questions.map((q) => q.text));
    candidateLists.addAll(
      questions.map((q) => q.candidates.map((t) => t.id).toList()),
    );
    if (error != null) throw DecisionError(error!);
    final result = {
      for (final q in questions)
        q.eventKey: choices.containsKey(q.text)
            ? (choices[q.text]!.threadId == null ||
                      q.candidates.any((t) => t.id == choices[q.text]!.threadId)
                  ? choices[q.text]!
                  : (threadId: null, probability: .9))
            : (threadId: q.candidates.first.id, probability: .89),
    };
    final callback = afterChoose;
    afterChoose = null;
    if (callback != null) await callback();
    return result;
  }

  @override
  Future<Map<String, ThreadClassification>> classify(
    List<ThreadKindQuestion> questions, {
    required BeforeDecisionRequest beforeRequest,
  }) async {
    await beforeRequest();
    classifyCalls++;
    classified.addAll(
      questions.map((q) => threadAnswerKey(q.eventKey, q.threadId)),
    );
    if (error != null) throw DecisionError(error!);
    return {
      for (final q in questions)
        threadAnswerKey(q.eventKey, q.threadId):
            kinds[q.text] ?? kind('progress'),
    };
  }
}

void main() {
  setUpAll(tzdata.initializeTimeZones);
  late AppDb db;
  late Store s;
  late FakeClock clock;
  late CardCommands cards;
  late ThreadCommands threads;
  late FakeDecider decider;
  late Runner runner;
  setUp(() {
    db = assembledDb(NativeDatabase.memory());
    clock = FakeClock(DateTime.utc(2026, 11, 18, 12).millisecondsSinceEpoch);
    s = assembledStore(db, clock, newId: sequentialIds('s8'));
    cards = cardCommands(s);
    threads = ThreadCommands(s);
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

  Future<List<Row>> links(String card) => s.q(
    'SELECT l.*,e.ordinal FROM thread_event_links l JOIN events e ON e.event_key=l.event_key WHERE e.card_id=? ORDER BY e.ordinal,l.thread_id',
    [card],
  );
  Future<Row> job(String card) async => (await s.q(
    "SELECT * FROM processing_jobs WHERE kind='resolve_threads' AND subject_id=? ORDER BY rowid DESC LIMIT 1",
    [card],
  )).single;
  Future<void> queue(String card) => s.tx(() async {
    await enqueueThreadResolution(s, card);
  });
  Future<Row> event(String card, int ordinal) async => (await s.q(
    'SELECT * FROM events WHERE card_id=? AND ordinal=?',
    [card, ordinal],
  )).single;
  Future<List<Row>> pending(String card) => s.q(
    "SELECT * FROM pending_confirmations WHERE card_id=? AND kind='status_change' ORDER BY rowid",
    [card],
  );

  test('唯一名称/规范化别名只跳过 choose，仍分类；多个命中均 possible', () async {
    final id = await threads.createThread('课题实验', aliases: ['课题Ａ']);
    final card = await publish('今天课题A终于有进展。');
    final run = (await s.q('SELECT * FROM analysis_runs')).single;
    expect(await runner.runThreadsNext(), JobRunResult.done);
    expect(decider.chooseCalls, 0);
    expect(decider.classifyCalls, 1);
    expect(
      (await links(card)).single,
      allOf(
        containsPair('thread_id', id),
        containsPair('via', 'alias'),
        containsPair('state', 'linked'),
        containsPair('kind_effective', 'progress'),
      ),
    );
    expect((await s.q('SELECT * FROM analysis_runs')).single, run);
    await threads.createThread('另一条线', aliases: ['课题A']);
    expect(await runner.runThreadsNext(), JobRunResult.done);
    expect(await links(card), hasLength(2));
    expect(
      (await links(card))
          .every((l) => l['state'] == 'possible' && l['via'] == 'alias'),
      isTrue,
    );
    expect(decider.chooseCalls, 0);
  });

  test('clef 0.89 linked、0.70 possible，0.40 与 none 不归属，原分析轮次不改写', () async {
    final id = await threads.createThread('找房子');
    decider.choices.addAll({
      '看了两套房。': (threadId: id, probability: .89),
      '中介约了时间。': (threadId: id, probability: .70),
      '买了点菜。': (threadId: id, probability: .40),
      '今天跑步。': (threadId: null, probability: .91),
    });
    final card = await publish('看了两套房。中介约了时间。买了点菜。今天跑步。'),
        run = await s.q('SELECT * FROM analysis_runs');
    expect(await runner.runThreadsNext(), JobRunResult.done);
    final rows = await links(card);
    expect(
      rows.map(
        (l) => [l['ordinal'], l['state'], l['via'], l['model_choice_p']],
      ),
      [
        [0, 'linked', 'decision', .89],
        [1, 'possible', 'decision', .70],
      ],
    );
    expect(await s.q('SELECT * FROM analysis_runs'), run);
    expect((await job(card))['run_id'], isNull);
    final linked = rows.first['event_key'] as String;
    final unlinked = await threads.unlinkThread(linked, id);
    expect(
      (await s.q(
        "SELECT * FROM calibration_examples WHERE sample_kind='correction'",
      )).single,
      allOf(
        containsPair('task', 'thread_link'),
        containsPair('user_label', 'rejected'),
      ),
    );
    await UndoCommands(s).undo(unlinked);
    final changed = await threads.linkThread(linked, id, kind: 'mention');
    expect(
      (await s.q(
        "SELECT * FROM calibration_examples WHERE sample_kind='correction'",
      )).single,
      allOf(
        containsPair('task', 'thread_kind'),
        containsPair('user_label', 'mention'),
      ),
    );
    await UndoCommands(s).undo(changed);
    expect(
      await s.q(
        "SELECT * FROM calibration_examples WHERE sample_kind='correction'",
      ),
      isEmpty,
    );
  });

  test('确认/否定 possible 写校准与可撤销覆盖；永久拒绝重跑不再出现，手动归属始终优先', () async {
    final a = await threads.createThread('找房子'),
        b = await threads.createThread('课题实验');
    const text = '中介小刘说还有一套可以看。';
    decider.choices[text] = (threadId: a, probability: .70);
    final card = await publish(text);
    await runner.runThreadsNext();
    final key = (await event(card, 0))['event_key'] as String;
    final confirmed = await threads.confirmPossible(key, a);
    expect(
      (await links(card)).single,
      allOf(containsPair('state', 'linked'), containsPair('user_verified', 1)),
    );
    expect(
      await s.q(
        "SELECT * FROM calibration_examples WHERE sample_kind='correction'",
      ),
      hasLength(1),
    );
    await UndoCommands(s).undo(confirmed);
    expect((await links(card)).single['state'], 'possible');
    expect(
      await s.q(
        "SELECT * FROM calibration_examples WHERE sample_kind='correction'",
      ),
      isEmpty,
    );
    final rejected = await threads.rejectPossible(key, a);
    expect(await links(card), [
      allOf(
        containsPair('state', 'rejected'),
        containsPair('user_verified', 1),
      ),
    ]);
    expect(
      (await s.q("SELECT * FROM rejection_rules WHERE kind='thread_link'"))
          .single['rule_key'],
      '$a|$key',
    );
    await queue(card);
    await runner.runThreadsNext();
    expect(
      (await links(card))
          .every((l) => l['thread_id'] != a || l['state'] == 'rejected'),
      isTrue,
    );
    await UndoCommands(s).undo(rejected);
    expect(
      (await links(card)).single,
      allOf(containsPair('thread_id', a), containsPair('state', 'possible')),
    );
    final hand = await threads.linkThread(key, b);
    decider.kinds[text] = kind('unrelated', confidence: .8);
    await queue(card);
    await runner.runThreadsNext();
    expect(
      (await links(card)).singleWhere((l) => l['state'] == 'linked'),
      allOf(
        containsPair('thread_id', b),
        containsPair('kind_effective', 'progress'),
      ),
    );
    await UndoCommands(s).undo(hand);
    expect(
      (await links(card)).single,
      allOf(containsPair('thread_id', a), containsPair('state', 'possible')),
    );
  });

  test('四分类阈值、状态待确认目标 paused/ended，unclear 与已结束不提问；接受/否定均可撤销', () async {
    final id = await threads.createThread('课题');
    decider.kinds.addAll({
      '课题暂停两周。': kind('status_change', status: 'paused'),
      '课题又有进展。': kind('progress'),
      '提到课题而已。': kind('progress', confidence: .25),
      '课题似乎不相关。': kind('unrelated', confidence: .6),
      '课题情况还不清楚。': kind('status_change'),
    });
    final card = await publish('课题暂停两周。课题又有进展。提到课题而已。课题似乎不相关。课题情况还不清楚。');
    await runner.runThreadsNext();
    final rows = await links(card);
    expect(rows.map((l) => [l['kind_raw'], l['kind_effective'], l['state']]), [
      ['status_change', 'mention', 'linked'],
      ['progress', 'progress', 'linked'],
      ['progress', 'mention', 'linked'],
      ['unrelated', 'mention', 'rejected'],
      ['status_change', 'mention', 'linked'],
    ]);
    final p = (await pending(card)).single,
        details = jsonDecode(p['payload_json'] as String) as Map;
    expect(
      details,
      allOf(
        containsPair('threadId', id),
        containsPair('targetStatus', 'paused'),
        containsPair('probability', .91),
      ),
    );
    final command = await threads.answerStatusChange(p['id'] as String, true);
    expect(
      (await s.q('SELECT status FROM threads WHERE id=?', [
        id,
      ])).single['status'],
      'paused',
    );
    final history = (await s.q(
      "SELECT * FROM thread_status_history WHERE source='diary_explicit'",
    )).single;
    expect(
      history,
      allOf(
        containsPair('status', 'paused'),
        containsPair('evidence_event_key', details['eventKey']),
      ),
    );
    await UndoCommands(s).undo(command);
    expect((await pending(card)).single['state'], 'open');
    final no = await threads.answerStatusChange(p['id'] as String, false);
    expect((await pending(card)).single['state'], 'rejected');
    await UndoCommands(s).undo(no);
    expect((await pending(card)).single['state'], 'open');
    await threads.setThreadStatus(id, 'ended');
    await s.tx(() => rebuildProjection(s, card));
    expect((await pending(card)).single['state'], 'expired');
    final second = await publish('课题暂停两周。');
    await runner.runThreadsNext();
    expect(await pending(second), isEmpty);
  });

  test('无凭据保留唯一别名 linked/mention 并等待，注入 decider 后唤醒分类完成', () async {
    await threads.createThread('课题');
    final card = await publish('课题有了新结果。');
    final offline = Runner(s, FakeExtractor(), extractV3Schema);
    expect(await offline.runThreadsNext(), JobRunResult.waiting);
    expect(decider.chooseCalls + decider.classifyCalls, 0);
    expect(
      (await job(card)),
      allOf(
        containsPair('state', 'waiting_dependency'),
        containsPair('last_error_class', 'credentials'),
        containsPair('attempt', 0),
      ),
    );
    expect(
      (await links(card)).single,
      allOf(
        containsPair('via', 'alias'),
        containsPair('state', 'linked'),
        containsPair('kind_effective', 'mention'),
      ),
    );
    final http = NoRequestHttp();
    addTearDown(http.close);
    for (final credentials in [
      (account: '', token: 'token'),
      (account: 'account', token: ''),
      (account: '', token: ''),
    ]) {
      final empty = Runner(
        s,
        FakeExtractor(),
        extractV3Schema,
        threadDecider: ClefThreadDecider(
          CloudflareAi(
            http,
            account: credentials.account,
            token: credentials.token,
          ),
        ),
      );
      expect(await empty.wakeThreads(), 1);
      expect(await empty.runThreadsNext(), JobRunResult.waiting);
      expect(http.calls, 0);
      expect(
        await job(card),
        allOf(
          containsPair('state', 'waiting_dependency'),
          containsPair('last_error_class', 'credentials'),
          containsPair('attempt', 0),
        ),
      );
    }
    expect(await runner.wakeThreads(), 1);
    expect(await runner.runThreadsNext(), JobRunResult.done);
    expect((await links(card)).single['kind_effective'], 'progress');
  });

  test('超过15条仍完成，人工和唯一别名优先，仅对剩余事件使用召回候选', () async {
    final hand = await threads.createThread('手动'),
        alias = await threads.createThread('唯一标识');
    for (var i = 0; i < 14; i++) {
      await threads.createThread('其它$i');
    }
    final card = await publish('手动归入的事情。唯一标识有新结果。完全无写法命中。');
    await threads.linkThread(
      (await event(card, 0))['event_key'] as String,
      hand,
    );
    decider.choices['完全无写法命中。'] = (threadId: null, probability: .9);
    expect(await runner.runThreadsNext(), JobRunResult.done);
    expect(decider.chooseCalls, 1);
    expect(decider.classifyCalls, 1);
    expect((await job(card))['state'], 'done');
    final rows = await links(card);
    expect(rows, hasLength(2));
    expect(
      rows.singleWhere((l) => l['thread_id'] == hand),
      containsPair('kind_effective', 'progress'),
    );
    expect(
      rows.singleWhere((l) => l['thread_id'] == alias),
      allOf(
        containsPair('state', 'linked'),
        containsPair('kind_effective', 'progress'),
      ),
    );
  });

  test('编辑/重识别废弃旧来源输出；候选别名变化重排且上下文变化的在途结果不提交', () async {
    final id = await threads.createThread('课题');
    final card = await publish('整理了数据。');
    await runner.runThreadsNext();
    final original = (await s.q('SELECT * FROM analysis_runs')).single,
        hash = (await readThreadContext(s, card))!.hash;
    await cards.reanalyze(card);
    await runner.runNext();
    expect(await links(card), isEmpty);
    await runner.runThreadsNext();
    expect((await s.q('SELECT * FROM thread_resolution_outputs')).length, 2);
    await cards.editCard(card, '整理了新的数据。', expectedRevision: 1);
    await runner.runNext();
    expect(await links(card), isEmpty);
    decider.afterChoose = () async {
      await threads.createThread('新线');
    };
    expect(await runner.runThreadsNext(), JobRunResult.superseded);
    expect((await s.q('SELECT * FROM thread_resolution_outputs')).length, 2);
    expect(await runner.runThreadsNext(), JobRunResult.done);
    expect((await readThreadContext(s, card))!.hash, isNot(hash));
    await threads.editThread(id, addAliases: ['新数据']);
    final jobs = await s.q(
      "SELECT * FROM processing_jobs WHERE kind='resolve_threads' AND state='queued' AND subject_id=?",
      [card],
    );
    expect(jobs, hasLength(1));
    expect(
      (await s.q('SELECT * FROM analysis_runs WHERE id=?', [
        original['id'],
      ])).single,
      original,
    );
  });

  test('在途重新识别改变来源 run：旧 S8 不发布，重排当前卡后完成', () async {
    await threads.createThread('事项');
    final card = await publish('有新的进展。');
    final called = Completer<void>(), gate = Completer<void>();
    decider.afterChoose = () async {
      called.complete();
      await gate.future;
    };
    final running = runner.runThreadsNext();
    await called.future;
    await cards.reanalyze(card);
    await runner.runNext();
    gate.complete();
    expect(await running, JobRunResult.lost);
    expect(await s.q('SELECT * FROM thread_resolution_outputs'), isEmpty);
    expect(await runner.runThreadsNext(), JobRunResult.done);
    expect(
      (await s.q('SELECT * FROM thread_resolution_outputs'))
          .single['source_run_id'],
      (await readThreadContext(s, card))!.runId,
    );
  });

  test('归档只重建投影：隐藏该线并保留另一条已发布归属，撤销归档恢复，不新增归属任务', () async {
    final a = await threads.createThread('事项甲'),
        b = await threads.createThread('事项乙');
    decider.choices.addAll({
      '做了一件事。': (threadId: a, probability: .9),
      '另一件也完成了。': (threadId: b, probability: .9),
    });
    final card = await publish('做了一件事。另一件也完成了。');
    await runner.runThreadsNext();
    final before = await s.q(
      "SELECT * FROM processing_jobs WHERE kind='resolve_threads' ORDER BY rowid",
    );
    final archived = await threads.archiveThread(a);
    expect(
      (await links(card)).single,
      allOf(containsPair('thread_id', b), containsPair('state', 'linked')),
    );
    expect(
      await s.q(
        "SELECT * FROM processing_jobs WHERE kind='resolve_threads' ORDER BY rowid",
      ),
      before,
    );
    await UndoCommands(s).undo(archived);
    expect((await links(card)).map((l) => l['thread_id']).toSet(), {a, b});
    expect(
      await s.q(
        "SELECT * FROM processing_jobs WHERE kind='resolve_threads' ORDER BY rowid",
      ),
      before,
    );
  });

  test('手动归到已归档 A 的事件不再索要分类答案，重新识别后整卡归属完成且 B 写入', () async {
    final a = await threads.createThread('归档事项'),
        b = await threads.createThread('另一事项');
    const first = '曾经手动归入的事情。', second = '还有另一件新进展。';
    decider.choices[first] = (threadId: null, probability: .95);
    decider.choices[second] = (threadId: b, probability: .89);
    final card = await publish('$first$second');
    final key = (await event(card, 0))['event_key'] as String;
    await threads.linkThread(key, a);
    await threads.archiveThread(a);
    await cards.reanalyze(card);
    expect(await runner.runNext(), RunResult.done);
    expect((await event(card, 0))['event_key'], key);
    expect(
      await s.q(
        "SELECT * FROM user_overrides WHERE event_key=? AND thread_id=? AND target_kind='thread_link' AND revoked_utc_ms IS NULL",
        [key, a],
      ),
      hasLength(1),
    );
    final secondKey = (await event(card, 1))['event_key'] as String;
    expect(await runner.runThreadsNext(), JobRunResult.done);
    expect(
      await job(card),
      allOf(
        containsPair('state', 'done'),
        containsPair('attempt', 0),
        containsPair('last_error_class', null),
      ),
    );
    expect(decider.selected, contains(first), reason: '归档 A 不再阻止该事件进入候选判断');
    expect(decider.classified, [
      threadAnswerKey(secondKey, b),
    ], reason: '只要求实际发出的 B 分类题的答案');
    expect(
      (await links(card)).single,
      allOf(
        containsPair('thread_id', b),
        containsPair('event_key', secondKey),
        containsPair('state', 'linked'),
        containsPair('kind_effective', 'progress'),
      ),
    );
  });

  test('16条候选归档及撤销新建无需等待依赖，重复领取不会自我重排', () async {
    final ids = <String>[];
    for (var i = 0; i < 16; i++) {
      ids.add(await threads.createThread('候选$i'));
    }
    final card = await publish('做了一些新工作。');
    expect(await runner.runThreadsNext(), JobRunResult.done);
    expect(await runner.runThreadsNext(), isNull);
    final archive = await threads.archiveThread(ids.last);
    await UndoCommands(s).undo(archive);
    await queue(card);
    expect(await runner.runThreadsNext(), JobRunResult.done);
    expect((await job(card))['state'], 'done');
    expect(await runner.runThreadsNext(), isNull);
  });

  test('服务限流退避重试；无凭据错误不暂停抽取；每日2000次上限次日再排', () async {
    await threads.createThread('事项');
    final card = await publish('有新的结果。');
    decider.error = ProviderErrorKind.rateLimited;
    expect(await runner.runThreadsNext(), JobRunResult.retry);
    expect(
      await job(card),
      allOf(containsPair('state', 'retry_wait'), containsPair('attempt', 1)),
    );
    clock.advance(const Duration(seconds: 30));
    decider.error = ProviderErrorKind.auth;
    expect(await runner.runThreadsNext(), JobRunResult.waiting);
    expect((await job(card))['attempt'], 1);
    expect(
      await s.q("SELECT * FROM settings WHERE name='service_paused:extract'"),
      isEmpty,
    );
    decider.error = null;
    await runner.wakeThreads();
    await s.x(
      "INSERT INTO settings(name,value_json) VALUES ('clef_requests:2026-11-18','2000') ON CONFLICT(name) DO UPDATE SET value_json='2000'",
    );
    final calls = decider.chooseCalls;
    expect(await runner.runThreadsNext(), JobRunResult.waiting);
    expect(decider.chooseCalls, calls);
    expect(
      await job(card),
      allOf(
        containsPair('state', 'retry_wait'),
        containsPair('last_error_class', 'quota'),
      ),
    );
    clock.advance(const Duration(days: 1));
    expect(await runner.runThreadsNext(), JobRunResult.done);
    expect(
      (await s.q(
        "SELECT value_json FROM settings WHERE name='clef_requests:2026-11-19'",
      )).single['value_json'],
      '2',
    );
  });
}
