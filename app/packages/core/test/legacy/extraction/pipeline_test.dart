// S-C 验收（docs/m1-plan.md §6）：任务队列、发布守卫、轮次生命周期、检查点续跑、错误处理、事件身份、按卡重建、启动审计。
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:drift/drift.dart' show Variable;
import 'package:drift/native.dart';
import 'package:test/test.dart';
import 'package:timezone/data/latest.dart' as tzdata;
import 'package:zizhuan_core/infra/src/ai/envelope.dart';
import 'package:zizhuan_core/cards/src/cards.dart';
import 'package:zizhuan_core/base/src/clock.dart';
import 'package:zizhuan_core/base/src/ids.dart';
import 'package:zizhuan_core/infra/src/db/database.dart';
import 'package:zizhuan_core/legacy/extraction/src/pipeline/audit.dart';
import 'package:zizhuan_core/legacy/extraction/src/ai/extractor.dart';
import 'package:zizhuan_core/legacy/extraction/src/pipeline/queue.dart';
import 'package:zizhuan_core/legacy/extraction/src/pipeline/runner.dart';
import 'package:zizhuan_core/infra/src/db/store.dart';
import 'package:zizhuan_core/legacy/extraction/src/projection/rebuild.dart';
import 'package:zizhuan_core/infra/src/jobs/job_queue.dart';
import 'package:zizhuan_core/infra/src/commands/command_log.dart';
import 'package:zizhuan_core/assembly/assembly.dart';
import '../../support/convert_check.dart';

/// 按句号切段；每段一个事件；[times] 给某段加时间表达式（target=event）。
Map fakeV3(String text, {Map<int, String> times = const {}}) {
  final segs = RegExp(r'[^。]*。|[^。]+$').allMatches(text).map((m) => m[0]!).toList();
  return {
    'segments': [for (final s in segs) {'text': s}],
    'people': [], 'milestones': [], 'relations': [],
    'events': [
      for (var i = 0; i < segs.length; i++)
        {'segment': i, 'summary': '事件$i', 'tense': 'past', 'mentions': [], 'self_project_hint': 'none',
          'time_mentions': [if (times[i] != null) {'surface': times[i], 'occurrence': 1, 'role': 'when', 'target': 'event'}]},
    ],
  };
}

/// 假抽取服务：按脚本依次应答；脚本用完后按 [fakeV3] 正常应答。记录每次调用。
class FakeExtractor implements ChatExtractor {
  final script = <FutureOr<ExtractReply> Function(String text)>[];
  final calls = <({String text, List<String> repair})>[];
  Completer<void> _nextCall = Completer<void>();

  /// 下一次调用已记录且已取走对应应答脚本；在启动执行器前取得这个 Future。
  Future<void> get nextCall => _nextCall.future;

  @override
  Future<ExtractReply> extract(String text, String inputIso, {List<String> repairErrors = const []}) async {
    calls.add((text: text, repair: repairErrors));
    final respond = script.isEmpty ? null : script.removeAt(0);
    final called = _nextCall;
    _nextCall = Completer<void>();
    called.complete();
    return respond == null ? (error: null, raw: fakeV3(text)) : await respond(text);
  }

  void fail(ProviderErrorKind e, [int times = 1]) {
    for (var i = 0; i < times; i++) {
      script.add((_) => (error: e, raw: null));
    }
  }
}

void main() {
  setUpAll(tzdata.initializeTimeZones);
  final schema = jsonDecode(File('../../../lab/model-contract/extract_v3.schema.json').readAsStringSync()) as Map;
  late AppDb db;
  late Store s;
  late FakeClock clock;
  late FakeExtractor fx;
  late Runner runner;
  late CardCommands cmd;
  late JobQueue queue;

  setUp(() {
    db = assembledDb(NativeDatabase.memory());
    clock = FakeClock(DateTime.utc(2026, 11, 14, 14, 10).millisecondsSinceEpoch); // 上海 22:10
    s = assembledStore(db, clock, newId: sequentialIds('n'));
    fx = FakeExtractor();
    runner = Runner(s, fx, schema);
    cmd = cardCommands(s);
    queue = JobQueue(s);
  });
  tearDown(() => db.close());
  tearDown(() => checkPeopleConversion(s)); // 第 5 步对拍；后注册的先执行，在关库之前

  Future<Row> card(String id) async => (await s.q('SELECT * FROM cards WHERE id=?', [id])).single;
  Future<List<Row>> jobs() => s.q("SELECT * FROM processing_jobs WHERE kind='analyze_card' ORDER BY rowid"); // 测试用的顺序 ID 不能按字典序排（n10 < n4）
  Future<List<Row>> runs() => s.q('SELECT * FROM analysis_runs ORDER BY rowid');
  Future<List<String>> eventKeys(String c) async => [for (final r in await s.q('SELECT event_key FROM events WHERE card_id=? ORDER BY ordinal', [c])) r['event_key'] as String];
  Future<String> dump(String c) async => jsonEncode([
        await s.q('SELECT event_key, ordinal, span_start, span_end, summary, tense, source_revision, occurs_start_utc_ms, occurs_end_utc_ms, occurs_precision, occurs_status, '
            'occurs_source, occurrence_date, planned_for_date, sort_utc_ms FROM events WHERE card_id=? ORDER BY ordinal', [c]),
        await s.q('SELECT t.event_key, t.span_start, t.span_end, t.surface, t.role, t.target, r.status, r.start_utc_ms, r.end_utc_ms, r.precision, r.anchor_policy '
            'FROM temporal_mentions t JOIN temporal_resolutions r ON r.mention_id=t.id JOIN events e ON e.event_key=t.event_key WHERE e.card_id=? ORDER BY t.span_start', [c]),
        await s.q("SELECT event_key, anchor_start, anchor_end, anchor_text, state FROM event_identities WHERE card_id=? ORDER BY event_key", [c]),
      ]);

  /// 不变量：run_id 非空的终态任务其 run 有结局；非 running 任务没有租约字段（DDL 也兜底）；没有悬空的 run。
  Future<void> expectClosed() async {
    expect(await s.q("SELECT j.id FROM processing_jobs j JOIN analysis_runs r ON r.id=j.run_id WHERE j.state IN ('done','dead','cancelled') AND (r.outcome IS NULL OR r.finished_utc_ms IS NULL)"), isEmpty);
    expect(await s.q("SELECT id FROM processing_jobs WHERE state<>'running' AND (lease_token IS NOT NULL OR lease_until_utc_ms IS NOT NULL)"), isEmpty);
    expect(await s.q("SELECT id FROM analysis_runs WHERE outcome IS NULL AND id NOT IN (SELECT run_id FROM processing_jobs WHERE run_id IS NOT NULL AND state NOT IN ('done','dead','cancelled'))"), isEmpty);
  }

  group('主线', () {
    test('写卡片 → 排队 → 识别 → 发布：事件、时间、归属日', () async {
      fx.script.add((t) => (error: null, raw: fakeV3(t, times: {0: '昨天晚上', 1: '下周五'})));
      final c = await cmd.writeCard('昨天晚上和小张吃火锅。他说下周五去面试。');
      expect((await card(c))['analysis_state'], 'queued');
      expect((await card(c))['record_date'], '2026-11-14');
      expect(await runner.runNext(), RunResult.done);
      final ev = await s.q('SELECT * FROM events WHERE card_id=? ORDER BY ordinal', [c]);
      expect(ev, hasLength(2));
      expect(ev[0], allOf(containsPair('occurs_status', 'resolved'), containsPair('occurs_source', 'rule'), containsPair('occurrence_date', '2026-11-13'), containsPair('occurs_precision', 'part_of_day')));
      expect(ev[1]['occurrence_date'], '2026-11-20');
      expect(ev[0]['span_start'], 0);
      expect(ev[1]['span_start'], 11);
      expect(await s.q('SELECT surface, span_start FROM temporal_mentions ORDER BY span_start'), [
        {'surface': '昨天晚上', 'span_start': 0},
        {'surface': '下周五', 'span_start': 13},
      ]);
      final k = await card(c);
      expect([k['analysis_state'], k['projection_revision'], k['current_run_id']], ['done', 1, (await runs()).single['id']]);
      expect((await jobs()).single['state'], 'done');
      expect((await runs()).single['outcome'], 'done');
      await expectClosed();
      expect(await runner.runNext(), isNull);
    });

    test('没有时间表达式：发生时间取输入时间，归属日 = 记录日', () async {
      final c = await cmd.writeCard('和小张吃饭。');
      await runner.runNext();
      final e = (await s.q('SELECT * FROM events')).single;
      expect([e['occurs_status'], e['occurs_source'], e['occurs_precision'], e['occurrence_date'], e['sort_utc_ms']], ['none', 'default_input', 'unknown', '2026-11-14', (await card(c))['input_utc_ms']]);
    });

    test('I-2：清空投影后重建逐字段相同；连续重建两次相同；人工层不被触碰', () async {
      fx.script.add((t) => (error: null, raw: fakeV3(t, times: {0: '昨天晚上'})));
      final c = await cmd.writeCard('昨天晚上和小张吃火锅。他说下周五去面试。');
      await runner.runNext();
      final key = (await eventKeys(c)).first;
      await s.x("INSERT INTO user_overrides (id, card_id, base_revision, target_kind, event_key, operation, value_json, created_utc_ms) VALUES ('o1', ?, 1, 'event_summary', ?, 'set', '{\"summary\":\"x\"}', 1)", [c, key]);
      await s.tx(() => rebuildProjection(s, c)); // U2 摘要覆盖现已生效：基线须包含最新人工层。
      final before = await dump(c), human = await s.q('SELECT * FROM user_overrides');
      await s.x('DELETE FROM events WHERE card_id=?', [c]);
      await s.tx(() => rebuildProjection(s, c));
      expect(await dump(c), before);
      await s.tx(() => rebuildProjection(s, c));
      expect(await dump(c), before);
      expect(await s.q('SELECT * FROM user_overrides'), human);
    });
  });

  group('编辑、重新识别、删除', () {
    test('编辑：新 revision，旧投影保留但落后（I-5）；发布后事件身份保留', () async {
      final c = await cmd.writeCard('晚上和小张吃火锅。他说下周五去面试。');
      await runner.runNext();
      final keys = await eventKeys(c);
      await cmd.editCard(c, '周四晚上和小张吃烤肉。他说下周五去面试。', expectedRevision: 1);
      final k = await card(c);
      expect([k['revision'], k['analysis_generation'], k['analysis_state'], k['projection_revision']], [2, 2, 'queued', 1]);
      expect((await s.q('SELECT DISTINCT source_revision FROM events')).single['source_revision'], 1);
      expect((await s.q('SELECT content FROM card_revisions WHERE card_id=? AND revision=1', [c])).single['content'], '晚上和小张吃火锅。他说下周五去面试。');
      expect(await runner.runNext(), RunResult.done);
      expect(await eventKeys(c), keys);
      expect((await s.q('SELECT DISTINCT source_revision FROM events')).single['source_revision'], 2);
      expect((await card(c))['projection_revision'], 2);
      await expectClosed();
    });

    test('带旧 revision 的编辑被拒绝；空正文被拒绝', () async {
      final c = await cmd.writeCard('和小张吃饭。');
      await cmd.editCard(c, '和小张吃面。', expectedRevision: 1);
      expect(() => cmd.editCard(c, '和小张喝茶。', expectedRevision: 1), throwsA(isA<CommandRejected>().having((e) => e.reason, 'reason', 'revision_conflict')));
      expect(() => cmd.editCard(c, '  ', expectedRevision: 2), throwsA(isA<CommandRejected>()));
      expect(() => cmd.writeCard(''), throwsA(isA<CommandRejected>()));
    });

    test('还没领取就编辑：旧任务取消且没有 run（允许）；新任务照常', () async {
      final c = await cmd.writeCard('和小张吃饭。');
      await cmd.editCard(c, '和小张吃面。', expectedRevision: 1);
      final js = await jobs();
      expect([for (final j in js) [j['state'], j['run_id'], j['target_revision']]], [['cancelled', null, 1], ['queued', null, 2]]);
      expect(await runs(), isEmpty);
      expect(await runner.runNext(), RunResult.done);
      await expectClosed();
    });

    test('手动重新识别：新任务、新 run；事件身份不变', () async {
      final c = await cmd.writeCard('和小张吃饭。');
      await runner.runNext();
      final keys = await eventKeys(c), run1 = (await card(c))['current_run_id'];
      await cmd.reanalyze(c);
      expect(await runner.runNext(), RunResult.done);
      expect(await jobs(), hasLength(2));
      expect(await runs(), hasLength(2));
      expect((await card(c))['current_run_id'], isNot(run1));
      expect(await eventKeys(c), keys);
      await expectClosed();
    });

    test('删除：取消任务；已删除的卡不能重新识别、不能编辑；队列里没有它', () async {
      final c = await cmd.writeCard('和小张吃饭。');
      await cmd.deleteCard(c);
      expect((await jobs()).single['state'], 'cancelled');
      expect((await card(c))['purge_after_utc_ms'], clock.ms + 30 * 86400000);
      expect(() => cmd.reanalyze(c), throwsA(isA<CommandRejected>().having((e) => e.reason, 'reason', 'deleted')));
      expect(() => cmd.editCard(c, 'x', expectedRevision: 1), throwsA(isA<CommandRejected>()));
      expect(await runner.runNext(), isNull);
      await expectClosed();
    });
  });

  group('发布守卫（等模型期间出了别的事）', () {
    /// 领取并开始执行，停在等模型返回的地方。
    Future<(Job, Future<RunResult>, Completer<void>)> startPending() async {
      final gate = Completer<void>();
      fx.script.add((t) async {
        await gate.future;
        return (error: null, raw: fakeV3(t));
      });
      final j = (await queue.claim())!;
      final called = fx.nextCall;
      final pending = runner.run(j);
      await called;
      return (j, pending, gate);
    }

    test('已删除 → 不发布；run 作废', () async {
      final c = await cmd.writeCard('和小张吃饭。');
      final (_, pending, gate) = await startPending();
      await cmd.deleteCard(c);
      gate.complete();
      expect(await pending, RunResult.lost, reason: '任务已被取消：检查点就写不进去');
      expect(await eventKeys(c), isEmpty);
      expect((await card(c))['current_run_id'], isNull);
      expect((await runs()).single['outcome'], 'superseded');
      expect(await s.q('SELECT * FROM run_outputs'), isEmpty, reason: '失去令牌的执行者不得写检查点');
      await expectClosed();
    });

    test('revision 变了（编辑）→ 旧结果不发布，新任务照常发布', () async {
      final c = await cmd.writeCard('和小张吃饭。');
      final (_, pending, gate) = await startPending();
      await cmd.editCard(c, '和小张、老李吃饭。', expectedRevision: 1);
      gate.complete();
      expect(await pending, RunResult.lost);
      expect(await eventKeys(c), isEmpty);
      expect(await runner.runNext(), RunResult.done);
      expect((await s.q('SELECT span_end, source_revision FROM events')).single, {'span_end': 9, 'source_revision': 2});
      expect([for (final r in await runs()) r['outcome']], ['superseded', 'done']);
      await expectClosed();
    });

    test('generation 变了（重新识别）→ 旧结果不发布', () async {
      final c = await cmd.writeCard('和小张吃饭。');
      final (_, pending, gate) = await startPending();
      await cmd.reanalyze(c);
      gate.complete();
      expect(await pending, RunResult.lost);
      expect(await runner.runNext(), RunResult.done);
      expect([for (final r in await runs()) r['outcome']], ['superseded', 'done']);
      await expectClosed();
    });

    test('检查点已写、发布前卡片被编辑 → 守卫拒绝（superseded），任务与 run 收尾', () async {
      final c = await cmd.writeCard('和小张吃饭。');
      final j = (await queue.claim())!;
      // 抽取与检查点完成后、发布前插入一次编辑：用"第二次领取同一任务续跑"来模拟发布阶段
      expect(await queue.checkpoint(j, 'extract', {...fakeV3('和小张吃饭。'), '_fallback': false}), isTrue);
      // 直接改卡片的 revision 而不取消任务，单独触发 revision 守卫
      await s.x('UPDATE cards SET revision=2 WHERE id=?', [c]);
      expect(await runner.run(j), RunResult.superseded);
      expect((await jobs()).single['state'], 'cancelled');
      expect((await runs()).single['outcome'], 'superseded');
      expect(await eventKeys(c), isEmpty);
      await expectClosed();
    });

    test('generation 守卫、删除守卫各自单独触发', () async {
      for (final sql in ['UPDATE cards SET analysis_generation=9 WHERE id=?', 'UPDATE cards SET deleted_utc_ms=1, purge_after_utc_ms=2 WHERE id=?']) {
        final c = await cmd.writeCard('和小张吃饭。');
        final j = (await queue.claim())!;
        await queue.checkpoint(j, 'extract', {...fakeV3('和小张吃饭。'), '_fallback': false});
        await s.x(sql, [c]);
        expect(await runner.run(j), RunResult.superseded, reason: sql);
        expect(await eventKeys(c), isEmpty);
      }
      await expectClosed();
    });

    test('租约过期被接管：复用同一个 run；旧执行者什么都写不进去；接管者发布', () async {
      final c = await cmd.writeCard('和小张吃饭。');
      final (first, slow, gate) = await startPending();
      expect(fx.calls, hasLength(1), reason: '旧执行者已取走带 gate 的应答，接管者不会被它阻塞');
      clock.advance(const Duration(seconds: 61));
      final second = (await queue.claim())!;
      expect([second.id, second.runId], [first.id, first.runId]);
      expect(second.token, isNot(first.token));
      expect(await queue.renew(first), isFalse, reason: '旧执行者续租影响 0 行 → 放弃');
      expect(await runner.run(second), RunResult.done);
      expect(fx.calls, hasLength(2));
      gate.complete();
      expect(await slow, RunResult.lost);
      expect(await runs(), hasLength(1));
      expect((await runs()).single['outcome'], 'done');
      expect((await card(c))['current_run_id'], first.runId);
      expect(await s.q('SELECT stage FROM run_outputs ORDER BY rowid'), [{'stage': 'extract'}, {'stage': 'time'}], reason: '每个阶段只写一次');
      await expectClosed();
    });

    test('租约到期但没人接管：自己不能发布，但任务没丢——再次领取后从检查点发布', () async {
      final c = await cmd.writeCard('和小张吃饭。');
      final j = (await queue.claim())!;
      await queue.checkpoint(j, 'extract', {...fakeV3('和小张吃饭。'), '_fallback': false});
      clock.advance(const Duration(seconds: 61));
      expect(await runner.run(j), RunResult.lost, reason: '只是令牌失效：什么都不写，不取消任务');
      expect(await eventKeys(c), isEmpty);
      expect((await jobs()).single['state'], 'running');
      expect((await runs()).single['outcome'], isNull, reason: 'run 与检查点保留');
      // 过期的任务可以被再次领取，从检查点续跑，不再调用模型
      expect(await runner.runNext(), RunResult.done);
      expect(fx.calls, isEmpty);
      expect((await card(c))['analysis_state'], 'done');
      expect(await runs(), hasLength(1));
      await expectClosed();
    });

    test('续租：有效时延长，返回 true', () async {
      await cmd.writeCard('和小张吃饭。');
      final j = (await queue.claim())!;
      clock.advance(const Duration(seconds: 40));
      expect(await queue.renew(j), isTrue);
      clock.advance(const Duration(seconds: 40));
      expect(await queue.holds(j), isTrue, reason: '续租后租约到 40s+60s');
    });

    test('领取是原子的：一个任务只会被领走一次', () async {
      await cmd.writeCard('和小张吃饭。');
      final got = await Future.wait([queue.claim(), queue.claim(), queue.claim()]);
      expect(got.whereType<Job>(), hasLength(1));
    });

    test('重建中途失败：整笔发布回滚，current_run_id 不变，任务进入重试', () async {
      final c = await cmd.writeCard('和小张吃饭。');
      final j = (await queue.claim())!;
      // 检查点里放一份与正文对不上的切分 → 重建抛错
      await queue.checkpoint(j, 'extract', {...fakeV3('别的内容。'), '_fallback': false});
      expect(await runner.run(j), RunResult.retry);
      final k = await card(c);
      expect([k['current_run_id'], k['projection_revision']], [null, null]);
      expect(await eventKeys(c), isEmpty);
      expect(await s.q('SELECT * FROM event_identities'), isEmpty);
      expect((await jobs()).single, allOf(containsPair('state', 'retry_wait'), containsPair('last_error_class', 'publish_failed')));
      await expectClosed();
    });
  });

  group('错误处理（06 §8.3）', () {
    test('超时：退避 30s 后重试，重试时复用 run', () async {
      final c = await cmd.writeCard('和小张吃饭。');
      fx.fail(ProviderErrorKind.timeout);
      expect(await runner.runNext(), RunResult.retry);
      final j = (await jobs()).single;
      expect([j['state'], j['last_error_class'], j['next_attempt_utc_ms']], ['retry_wait', 'timeout', clock.ms + 30000]);
      expect(await runner.runNext(), isNull, reason: '还没到重试时间');
      clock.advance(const Duration(seconds: 30));
      expect(await runner.runNext(), RunResult.done);
      expect(await runs(), hasLength(1));
      expect((await card(c))['analysis_state'], 'done');
      await expectClosed();
    });

    test('每类传输错误都进入重试：network、unavailable（含 200+错误体）、rate_limited', () async {
      for (final e in [ProviderErrorKind.network, ProviderErrorKind.unavailable, ProviderErrorKind.rateLimited]) {
        await cmd.writeCard('和小张吃饭。${e.name}');
        fx.fail(e);
        expect(await runner.runNext(), RunResult.retry, reason: e.name);
      }
      expect([for (final j in await jobs()) j['last_error_class']], ['network', 'unavailable', 'rateLimited']);
    });

    test('连续 6 次失败 → dead，run 置 failed，卡片 failed；退避依次 30s、2min、10min、1h、6h', () async {
      final c = await cmd.writeCard('和小张吃饭。');
      fx.fail(ProviderErrorKind.unavailable, 6);
      final waits = <int>[];
      for (var i = 0; i < 6; i++) {
        expect(await runner.runNext(), i < 5 ? RunResult.retry : RunResult.dead);
        final j = (await jobs()).single;
        if (j['state'] == 'retry_wait') {
          waits.add((j['next_attempt_utc_ms'] as int) - clock.ms);
          clock.ms = j['next_attempt_utc_ms'] as int;
        }
      }
      expect(waits, backoffMs);
      expect((await jobs()).single['state'], 'dead');
      expect((await runs()).single['outcome'], 'failed');
      expect((await card(c))['analysis_state'], 'failed');
      expect(await runner.runNext(), isNull);
      await expectClosed();
    });

    test('密钥错误 / 余额不足：不消耗重试次数，暂停服务；恢复后继续', () async {
      for (final e in [ProviderErrorKind.auth, ProviderErrorKind.paymentRequired]) {
        final c = await cmd.writeCard('和小张吃饭。${e.name}');
        fx.fail(e);
        expect(await runner.runNext(), RunResult.paused);
        final j = (await s.q("SELECT * FROM processing_jobs WHERE kind='analyze_card' AND subject_id=?", [c])).single;
        expect([j['state'], j['attempt'], j['last_error_class']], ['queued', 0, e.name]);
        expect((await card(c))['analysis_state'], 'paused');
        expect(await runner.runNext(), isNull, reason: '暂停期间不领取');
        await resumeModelService(s);
        expect(await runner.runNext(), RunResult.done);
        expect((await card(c))['analysis_state'], 'done');
      }
      await expectClosed();
    });

    test('截断或非 JSON（bad_response）：立即再试一次，成功就正常发布', () async {
      await cmd.writeCard('和小张吃饭。');
      fx.fail(ProviderErrorKind.badResponse);
      expect(await runner.runNext(), RunResult.done);
      expect(fx.calls, hasLength(2));
    });

    test('整卡致命（段拼不回原文）：结构修复一次并带上错误；修复成功只写一次检查点', () async {
      final c = await cmd.writeCard('和小张吃饭。');
      fx.script.add((t) => (error: null, raw: fakeV3('$t多出来的字')));
      expect(await runner.runNext(), RunResult.done);
      expect(fx.calls, hasLength(2));
      expect(fx.calls[1].repair, contains('concat != text'));
      expect(await s.q('SELECT stage FROM run_outputs ORDER BY rowid'), [{'stage': 'extract'}, {'stage': 'time'}], reason: '每个阶段只写一次');
      expect((await jobs()).single['repair_used'], 1);
      expect((await card(c))['analysis_state'], 'done');
    });

    test('修复后仍然致命 → 降级为一卡一事件（fallback）', () async {
      final c = await cmd.writeCard('和小张吃饭。他走了。');
      fx.script
        ..add((t) => (error: null, raw: {'oops': 1}))
        ..add((t) => (error: null, raw: fakeV3('不相干')));
      expect(await runner.runNext(), RunResult.fallback);
      expect((await card(c))['analysis_state'], 'fallback');
      expect((await runs()).single['outcome'], 'fallback');
      expect((await s.q('SELECT span_start, span_end, tense FROM events')).single, {'span_start': 0, 'span_end': 10, 'tense': 'unknown'});
      await expectClosed();
    });

    test('单项错误（时间表达式在段里找不到）：丢掉这一项，其余照常', () async {
      fx.script.add((t) => (error: null, raw: fakeV3(t, times: {0: '大后天'})));
      await cmd.writeCard('和小张吃饭。');
      expect(await runner.runNext(), RunResult.done);
      expect(await s.q('SELECT * FROM temporal_mentions'), isEmpty);
      expect(jsonDecode((await s.q("SELECT dropped_items_json FROM run_outputs WHERE stage='extract'")).single['dropped_items_json'] as String), ['time 大后天#1 not found in segment']);
    });

    test('检查点续跑：发布失败后重试不再调用模型', () async {
      final c = await cmd.writeCard('和小张吃饭。');
      final j = (await queue.claim())!;
      await queue.checkpoint(j, 'extract', {...fakeV3('和小张吃饭。'), '_fallback': false});
      await queue.fail(j, 'publish_failed');
      clock.advance(const Duration(seconds: 30));
      expect(await runner.runNext(), RunResult.done);
      expect(fx.calls, isEmpty, reason: '已经付费的抽取不重做');
      expect((await card(c))['analysis_state'], 'done');
    });
  });

  group('事件身份与整件事级覆盖', () {
    Future<void> override(String c, String key) => s.x(
        "INSERT INTO user_overrides (id, card_id, base_revision, target_kind, event_key, operation, value_json, created_utc_ms) VALUES (?, ?, 1, 'event_summary', ?, 'set', '{}', 1)",
        [s.newId(), c, key]);
    Future<List<String>> states() async => [for (final r in await s.q('SELECT remap_state FROM user_overrides ORDER BY id')) r['remap_state'] as String];

    test('段内文字变了（切分不变，例如"吃火锅"→"吃烤肉"）：身份沿用，但整件事级覆盖进 needs_review；没变的那段不受影响', () async {
      final c = await cmd.writeCard('晚上和小张吃火锅。他说下周五去面试。');
      await runner.runNext();
      final keys = await eventKeys(c);
      await override(c, keys[0]);
      await override(c, keys[1]);
      await cmd.editCard(c, '晚上和小张吃烤肉。他说下周五去面试。', expectedRevision: 1);
      expect(await s.q('SELECT event_key, remap_state FROM user_overrides'),
          unorderedEquals([{'event_key': keys[0], 'remap_state': 'needs_review'}, {'event_key': keys[1], 'remap_state': 'ok'}]), reason: '编辑事务里就标记');
      await runner.runNext();
      expect(await eventKeys(c), keys);
      expect(await s.q('SELECT event_key, remap_state FROM user_overrides'),
          unorderedEquals([{'event_key': keys[0], 'remap_state': 'needs_review'}, {'event_key': keys[1], 'remap_state': 'ok'}]));
    });

    test('一句拆成两句（平分，有歧义）：身份沿用左半，覆盖进 needs_review', () async {
      final c = await cmd.writeCard('一二三四五六七八九。');
      await runner.runNext();
      final key = (await eventKeys(c)).single;
      await override(c, key);
      await cmd.editCard(c, '一二三四。六七八九。', expectedRevision: 1);
      await runner.runNext();
      expect((await eventKeys(c)).first, key);
      expect(await states(), ['needs_review']);
    });

    test('整句删掉：身份退役，覆盖进 needs_review；另一句的身份与覆盖不受影响', () async {
      final c = await cmd.writeCard('晚上和小张吃火锅。他说下周五去面试。');
      await runner.runNext();
      final keys = await eventKeys(c);
      await override(c, keys[0]);
      await override(c, keys[1]);
      await cmd.editCard(c, '他说下周五去面试。', expectedRevision: 1);
      await runner.runNext();
      expect(await eventKeys(c), [keys[1]]);
      expect((await s.q('SELECT state FROM event_identities WHERE event_key=?', [keys[0]])).single['state'], 'retired');
      expect(await s.q("SELECT event_key, remap_state FROM user_overrides ORDER BY event_key"),
          unorderedEquals([{'event_key': keys[0], 'remap_state': 'needs_review'}, {'event_key': keys[1], 'remap_state': 'ok'}]));
    });

    test('模型这次把两句合成一句：左身份沿用、右身份退役，两边的覆盖都进 needs_review', () async {
      final c = await cmd.writeCard('一二三。四五六。');
      await runner.runNext();
      final keys = await eventKeys(c);
      await override(c, keys[0]);
      await override(c, keys[1]);
      fx.script.add((t) => (error: null, raw: fakeV3(t)..['segments'] = [{'text': t}]..['events'] = [(fakeV3(t)['events'] as List).first]));
      await cmd.reanalyze(c);
      expect(await runner.runNext(), RunResult.done);
      expect(await eventKeys(c), [keys[0]]);
      expect(await states(), ['needs_review', 'needs_review']);
    });
  });

  group('第 4 轮评审补的用例', () {
    test('整段替换（"吃饭"→"睡觉"）：身份沿用，不是退役', () async {
      final c = await cmd.writeCard('吃饭');
      await runner.runNext();
      final key = (await eventKeys(c)).single;
      await cmd.editCard(c, '睡觉', expectedRevision: 1);
      await runner.runNext();
      expect(await eventKeys(c), [key]);
      expect((await s.q('SELECT state, anchor_text FROM event_identities')).single, {'state': 'active', 'anchor_text': '睡觉'});
    });

    test('周期续租：三次慢请求累计 75 秒，同一执行者照样完成；不续租则中途失去令牌并停止后续请求', () async {
      Future<RunResult> slowRun(Duration renewEvery) async {
        final r = Runner(s, fx, schema, renewEvery: renewEvery);
        Future<ExtractReply> slow(ExtractReply reply) async {
          clock.advance(const Duration(seconds: 25));
          await Future<void>.delayed(const Duration(milliseconds: 40)); // 让续租定时器有机会触发
          return reply;
        }

        fx.script
          ..add((t) => slow((error: ProviderErrorKind.badResponse, raw: null))) // → 立即重试
          ..add((t) => slow((error: null, raw: fakeV3('$t多'))))                 // → 结构修复
          ..add((t) => slow((error: null, raw: fakeV3(t))));
        return r.run((await queue.claim())!);
      }

      final c1 = await cmd.writeCard('和小张吃饭。');
      expect(await slowRun(const Duration(milliseconds: 5)), RunResult.done);
      expect(fx.calls, hasLength(3));
      expect((await card(c1))['analysis_state'], 'done');

      fx.calls.clear();
      final c2 = await cmd.writeCard('和老李喝茶。');
      expect(await slowRun(const Duration(hours: 1)), RunResult.lost);
      expect((await card(c2))['current_run_id'], isNull);
      fx.script.clear();
      await expectClosed();
    });

    test('失去令牌的旧执行者收到"密钥错误"：不得暂停服务', () async {
      await cmd.writeCard('和小张吃饭。');
      final gate = Completer<void>();
      fx.script.add((t) async {
        await gate.future;
        return (error: ProviderErrorKind.auth, raw: null);
      });
      final a = (await queue.claim())!;
      final called = fx.nextCall;
      final slow = runner.run(a);
      await called;
      clock.advance(const Duration(seconds: 61));
      final b = (await queue.claim())!; // 接管
      gate.complete();
      expect(await slow, RunResult.lost);
      expect(fx.calls, hasLength(1), reason: '密钥错误由旧执行者收到');
      expect(await queue.paused, isFalse);
      expect(await runner.run(b), RunResult.done);
      expect(fx.calls, hasLength(2));
    });

    test('结构修复请求超时：重试后不再修第二次（一个任务只修一次）', () async {
      final c = await cmd.writeCard('和小张吃饭。');
      fx.script
        ..add((t) => (error: null, raw: fakeV3('$t多')))                       // 致命 → 修复
        ..add((t) => (error: ProviderErrorKind.timeout, raw: null))            // 修复请求超时
        ..add((t) => (error: null, raw: fakeV3('$t多')));                      // 重试后仍致命 → 不再修复，直接降级
      expect(await runner.runNext(), RunResult.retry);
      expect((await jobs()).single['repair_used'], 1, reason: '发修复请求前已落库');
      clock.advance(const Duration(seconds: 30));
      expect(await runner.runNext(), RunResult.fallback);
      expect([for (final x in fx.calls) x.repair.isNotEmpty], [false, true, false]);
      expect((await card(c))['analysis_state'], 'fallback');
      await expectClosed();
    });

    test('降级结果写了检查点、发布失败后再次领取：仍以 fallback 发布', () async {
      final c = await cmd.writeCard('和小张吃饭。');
      final j = (await queue.claim())!;
      await queue.checkpoint(j, 'extract', {'segments': [{'text': '和小张吃饭。'}], 'people': [], 'milestones': [], 'relations': [],
        'events': [{'segment': 0, 'summary': '', 'tense': 'unknown', 'mentions': [], 'time_mentions': [], 'self_project_hint': 'none'}], '_fallback': true}, ['concat != text']);
      await queue.fail(j, 'publish_failed');
      clock.advance(const Duration(seconds: 30));
      expect(await runner.runNext(), RunResult.fallback);
      expect((await runs()).single['outcome'], 'fallback');
      expect((await card(c))['analysis_state'], 'fallback');
    });

    test('时间是阶段输出：抽取已完成、时间未完成时只补时间；重建只读输出、不重新解析', () async {
      fx.script.add((t) => (error: null, raw: fakeV3(t, times: {0: '昨天晚上'})));
      final c = await cmd.writeCard('昨天晚上和小张吃火锅。');
      await runner.runNext();
      expect([for (final r in await s.q('SELECT stage FROM run_outputs ORDER BY rowid')) r['stage']], ['extract', 'time']);
      // 把保存的时间输出改掉再重建：投影跟着输出走，证明重建没有重新运行时间规则
      final row = (await s.q("SELECT payload_json FROM run_outputs WHERE stage='time'")).single;
      final t = jsonDecode(row['payload_json'] as String) as Map;
      ((t['events'] as List).first as Map)['occurrence_date'] = '2001-01-01';
      await s.x("UPDATE run_outputs SET payload_json=? WHERE stage='time'", [jsonEncode(t)]);
      await s.tx(() => rebuildProjection(s, c));
      expect((await s.q('SELECT occurrence_date FROM events')).single['occurrence_date'], '2001-01-01');
      // 只有 extract 检查点的任务续跑：补出 time，不调用模型
      fx.calls.clear();
      final c2 = await cmd.writeCard('和老李喝茶。');
      final j = (await queue.claim())!;
      await queue.checkpoint(j, 'extract', {...fakeV3('和老李喝茶。'), '_fallback': false});
      expect(await runner.run(j), RunResult.done);
      expect(fx.calls, isEmpty);
      expect(await s.q("SELECT stage FROM run_outputs WHERE run_id=? ORDER BY rowid", [j.runId]), [{'stage': 'extract'}, {'stage': 'time'}]);
      expect((await card(c2))['analysis_state'], 'done');
    });

    test('抽取服务直接抛异常：按网络错误进入重试，执行循环不退出', () async {
      await cmd.writeCard('和小张吃饭。');
      fx.script.add((t) => throw const FormatException('boom'));
      expect(await runner.runNext(), RunResult.retry);
      expect((await jobs()).single, allOf(containsPair('state', 'retry_wait'), containsPair('last_error_class', 'network')));
    });

    test('请求不被接受（4xx）：这张卡直接失败，不暂停服务，不影响别的卡', () async {
      final c = await cmd.writeCard('和小张吃饭。');
      final other = await cmd.writeCard('和老李喝茶。');
      fx.fail(ProviderErrorKind.badRequest);
      expect(await runner.runNext(), RunResult.dead);
      expect((await card(c))['analysis_state'], 'failed');
      expect(await queue.paused, isFalse);
      expect(await runner.runNext(), RunResult.done);
      expect((await card(other))['analysis_state'], 'done');
      await expectClosed();
    });

    test('两个锚点完全相同的旧身份对一个段：两者的整件事级覆盖都进 needs_review', () async {
      final c = await cmd.writeCard('和小张吃饭。');
      await runner.runNext();
      final key = (await eventKeys(c)).single;
      await s.x("INSERT INTO event_identities (event_key, card_id, anchor_revision, anchor_start, anchor_end, anchor_text, anchor_before, anchor_after, state, created_utc_ms) "
          "VALUES ('twin', ?, 1, 0, 6, '和小张吃饭。', '', '', 'active', 1)", [c]);
      for (final k in [key, 'twin']) {
        await s.x("INSERT INTO user_overrides (id, card_id, base_revision, target_kind, event_key, operation, value_json, created_utc_ms) VALUES (?, ?, 1, 'event_tense', ?, 'set', '{}', 1)", [s.newId(), c, k]);
      }
      await cmd.reanalyze(c);
      await runner.runNext();
      expect({for (final r in await s.q('SELECT remap_state FROM user_overrides')) r['remap_state']}, {'needs_review'});
    });

    test('同一个时间词出现两次：按 occurrence 定位到第二处', () async {
      fx.script.add((t) => (error: null, raw: fakeV3(t)..['events'] = [
            {'segment': 0, 'summary': 'x', 'tense': 'past', 'mentions': [], 'self_project_hint': 'none',
              'time_mentions': [{'surface': '周五', 'occurrence': 2, 'role': 'when', 'target': 'other'}]},
          ]));
      await cmd.writeCard('周五开会，说下周五再定。');
      expect(await runner.runNext(), RunResult.done);
      expect((await s.q('SELECT span_start, span_end FROM temporal_mentions')).single, {'span_start': 7, 'span_end': 9});
    });

    test('模型把一个表情切成两半：整卡致命 → 触发结构修复', () async {
      const text = '好😀。';
      fx.script.add((t) => (error: null, raw: fakeV3(t)..['segments'] = [{'text': '好\u{D83D}'}, {'text': '\u{DE00}。'}]..['events'] = [
            for (var i = 0; i < 2; i++) {'segment': i, 'summary': 'x', 'tense': 'past', 'mentions': [], 'time_mentions': [], 'self_project_hint': 'none'},
          ]));
      await cmd.writeCard(text);
      expect(await runner.runNext(), RunResult.done);
      expect(fx.calls, hasLength(2));
      expect(fx.calls[1].repair.single, contains('grapheme'));
      expect((await s.q('SELECT span_start, span_end FROM events')).single, {'span_start': 0, 'span_end': 4});
    });

    test('后台 isolate 的数据库（正式运行的方式）：并发领取只有一个成功；事务中途抛错整笔回滚', () async {
      final dir = Directory.systemTemp.createTempSync('zz_bg_');
      final bg = assembledDb(NativeDatabase.createInBackground(File('${dir.path}/db')));
      final st = assembledStore(bg, clock, newId: sequentialIds('b'));
      final q2 = JobQueue(st);
      try {
        final c = await cardCommands(st).writeCard('和小张吃饭。');
        final got = await Future.wait([for (var i = 0; i < 5; i++) q2.claim()]);
        expect(got.whereType<Job>(), hasLength(1));
        await expectLater(
            st.tx(() async {
              await st.x("UPDATE cards SET content='改了' WHERE id=?", [c]);
              await st.q('SELECT 1');
              throw StateError('中途失败');
            }),
            throwsStateError);
        expect((await st.q('SELECT content FROM cards')).single['content'], '和小张吃饭。');
      } finally {
        await bg.close();
        dir.deleteSync(recursive: true);
      }
    });
  });

  group('第 5 轮复核补的用例', () {
    test('请求进行中任务被取消，旧请求返回"格式错误"：不再发第二次请求（请求是要花钱的）', () async {
      final c = await cmd.writeCard('和小张吃饭。');
      final gate = Completer<void>();
      fx.script.add((t) async {
        await gate.future;
        return (error: ProviderErrorKind.badResponse, raw: null);
      });
      final called = fx.nextCall;
      final pending = runner.run((await queue.claim())!);
      await called;
      await cmd.editCard(c, '和小张吃面。', expectedRevision: 1); // 5 秒时用户编辑，旧任务被取消
      gate.complete();
      expect(await pending, RunResult.lost);
      expect(fx.calls, hasLength(1), reason: '没有立即重试');
    });

    test('把一个已经失效的任务交给执行器：一次请求都不发', () async {
      final c = await cmd.writeCard('和小张吃饭。');
      final stale = (await queue.claim())!;
      await cmd.deleteCard(c);
      expect(await runner.run(stale), RunResult.lost);
      expect(fx.calls, isEmpty);
    });

    test('整卡致命后任务被取消：不发结构修复请求', () async {
      final c = await cmd.writeCard('和小张吃饭。');
      final gate = Completer<void>();
      fx.script.add((t) async {
        await gate.future;
        return (error: null, raw: fakeV3('$t多'));
      });
      final called = fx.nextCall;
      final pending = runner.run((await queue.claim())!);
      await called;
      await cmd.reanalyze(c);
      gate.complete();
      expect(await pending, RunResult.lost);
      expect(fx.calls, hasLength(1));
      expect((await jobs()).first['repair_used'], 0);
    });

    test('失败次数预算：立即重试也失败算两次；三轮之后（第 6 次失败）dead', () async {
      final c = await cmd.writeCard('和小张吃饭。');
      final seen = <int>[];
      for (var round = 0; round < 3; round++) {
        fx
          ..fail(ProviderErrorKind.badResponse)
          ..fail(ProviderErrorKind.timeout);
        final r = await runner.runNext();
        final j = (await jobs()).single;
        seen.add(j['attempt'] as int);
        expect(r, round < 2 ? RunResult.retry : RunResult.dead);
        if (j['state'] == 'retry_wait') clock.ms = j['next_attempt_utc_ms'] as int;
      }
      expect(seen, [2, 4, 6]);
      expect((await card(c))['analysis_state'], 'failed');
      await expectClosed();
    });

    test('被接管、重启续跑不消耗失败次数预算', () async {
      await cmd.writeCard('和小张吃饭。');
      await queue.claim();
      clock.advance(const Duration(seconds: 61));
      await queue.claim(); // 接管
      await startupAudit(s); // 重启
      await queue.claim();
      expect((await jobs()).single['attempt'], 0);
    });

    test('界面的 watch 查询：事务里的中间状态永远看不到；回滚后也不会看到没提交的值', () async {
      final c = await cmd.writeCard('和小张吃饭。');
      final seen = <String>[];
      final sub = db.customSelect('SELECT content FROM cards WHERE id=?', variables: [Variable<String>(c)], readsFrom: {db.cards}).watch().listen((rows) => seen.add(rows.single.read<String>('content')));
      await pumpEventQueue();
      await s.tx(() async {
        await s.x("UPDATE cards SET content='中间状态' WHERE id=?", [c]);
        await pumpEventQueue();
        await s.x("UPDATE cards SET content='提交后的值' WHERE id=?", [c]);
      });
      await pumpEventQueue();
      await expectLater(
          s.tx(() async {
            await s.x("UPDATE cards SET content='会被回滚' WHERE id=?", [c]);
            await pumpEventQueue();
            throw StateError('回滚');
          }),
          throwsStateError);
      await pumpEventQueue();
      await sub.cancel();
      expect(seen.toSet(), {'和小张吃饭。', '提交后的值'});
      expect(seen.last, '提交后的值');
    });
  });

  group('启动审计', () {
    test('进程被杀时任务在跑：放回队列，保留 run 与检查点，续跑不重复调用模型', () async {
      final c = await cmd.writeCard('和小张吃饭。');
      final j = (await queue.claim())!;
      await queue.checkpoint(j, 'extract', {...fakeV3('和小张吃饭。'), '_fallback': false});
      // —— 进程被杀，重启 ——
      final r = await startupAudit(s);
      expect([r.requeued, r.runsClosed, r.mismatched], [1, 0, 0]);
      expect((await jobs()).single, allOf(containsPair('state', 'queued'), containsPair('lease_token', null), containsPair('run_id', j.runId)));
      expect(await runner.runNext(), RunResult.done);
      expect(fx.calls, isEmpty);
      expect((await card(c))['current_run_id'], j.runId);
      await expectClosed();
      expect((await startupAudit(s)).clean, isTrue);
    });

    test('终态任务的 run 没有结局、没有任务指向的 run、任务与 run 对不上：都修好', () async {
      final c = await cmd.writeCard('和小张吃饭。');
      final j = (await queue.claim())!;
      // 人为造出三种不一致
      await s.x("UPDATE processing_jobs SET state='cancelled', lease_token=NULL, lease_until_utc_ms=NULL WHERE id=?", [j.id]); // cancelled 但 run 没结局
      await s.x("INSERT INTO analysis_runs (id, card_id, card_revision, generation, config_hash, content_sha256, stages_json, started_utc_ms) VALUES ('orphan', ?, 1, 1, '', '', '{}', 1)", [c]);
      await s.x("INSERT INTO analysis_runs (id, card_id, card_revision, generation, config_hash, content_sha256, stages_json, started_utc_ms) VALUES ('wrong', ?, 7, 7, '', '', '{}', 1)", [c]);
      await s.x("INSERT INTO processing_jobs (id, kind, subject_id, target_revision, generation, idempotency_key, state, run_id, created_utc_ms) VALUES ('jw', 'analyze_card', ?, 1, 1, 'kw', 'queued', 'wrong', 1)", [c]);
      // 第四种：任务 done 但 run 没结局，且不是任何卡的当前轮次
      await s.x("INSERT INTO analysis_runs (id, card_id, card_revision, generation, config_hash, content_sha256, stages_json, started_utc_ms) VALUES ('doneless', ?, 1, 1, '', '', '{}', 1)", [c]);
      await s.x("INSERT INTO processing_jobs (id, kind, subject_id, target_revision, generation, idempotency_key, state, run_id, created_utc_ms) VALUES ('jd', 'analyze_card', ?, 1, 1, 'kd', 'done', 'doneless', 1)", [c]);
      final r = await startupAudit(s);
      expect(r.mismatched, 1);
      expect(r.runsClosed, 3);
      expect((await s.q("SELECT outcome FROM analysis_runs WHERE id='doneless'")).single['outcome'], 'superseded');
      expect(await s.q('SELECT id FROM analysis_runs WHERE outcome IS NULL'), isEmpty);
      expect((await s.q("SELECT state FROM processing_jobs WHERE id='jw'")).single['state'], 'cancelled');
      await expectClosed();
    });

    test('当前轮次没有结局且没有任务指向它：按卡片状态补上，不作废；重试中的任务指向的 run 不动', () async {
      final c = await cmd.writeCard('和小张吃饭。');
      await runner.runNext();
      final cur = (await card(c))['current_run_id'];
      await s.x('DELETE FROM processing_jobs');
      await s.x('UPDATE analysis_runs SET outcome=NULL, finished_utc_ms=NULL WHERE id=?', [cur]);
      // 另一张卡：失败一次、正在等重试，它的 run 还没有结局是正常的
      final c2 = await cmd.writeCard('和老李喝茶。');
      fx.fail(ProviderErrorKind.timeout);
      expect(await runner.runNext(), RunResult.retry);
      final waiting = (await s.q("SELECT run_id FROM processing_jobs WHERE kind='analyze_card' AND subject_id=?", [c2])).single['run_id'];
      final r = await startupAudit(s);
      expect([r.requeued, r.runsClosed, r.mismatched], [0, 1, 0]);
      expect((await s.q('SELECT outcome FROM analysis_runs WHERE id=?', [cur])).single['outcome'], 'done');
      expect((await s.q('SELECT outcome FROM analysis_runs WHERE id=?', [waiting])).single['outcome'], isNull);
      expect((await s.q("SELECT state FROM processing_jobs WHERE kind='analyze_card' AND subject_id=?", [c2])).single['state'], 'retry_wait');
    });

    test('当前轮次没有结局，同时有一个指向它却对不上的任务：当前轮次按卡片状态补上，不被作废', () async {
      final c = await cmd.writeCard('和小张吃饭。');
      await runner.runNext();
      final cur = (await card(c))['current_run_id'];
      await s.x('UPDATE analysis_runs SET outcome=NULL, finished_utc_ms=NULL WHERE id=?', [cur]);
      await s.x('UPDATE processing_jobs SET target_revision=9 WHERE run_id=?', [cur]); // 任务与 run 对不上
      final r = await startupAudit(s);
      expect(r.mismatched, 1);
      expect((await s.q('SELECT outcome, finished_utc_ms FROM analysis_runs WHERE id=?', [cur])).single, {'outcome': 'done', 'finished_utc_ms': clock.ms});
      expect((await card(c))['current_run_id'], cur);
    });

    test('有结局但没有结束时间的 run：补上结束时间', () async {
      final c = await cmd.writeCard('和小张吃饭。');
      await runner.runNext();
      await s.x('UPDATE analysis_runs SET finished_utc_ms=NULL');
      await startupAudit(s);
      expect((await s.q('SELECT outcome, finished_utc_ms FROM analysis_runs')).single, {'outcome': 'done', 'finished_utc_ms': clock.ms});
      expect((await card(c))['analysis_state'], 'done');
    });
  });
}
