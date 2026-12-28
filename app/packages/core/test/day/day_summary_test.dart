// 全天整理的调度与执行（docs/m3-day-summary-plan §5、§10 B）：用假整理器，不联网。
import 'dart:convert';
import 'dart:async';

import 'package:drift/native.dart';
import 'package:test/test.dart';
import 'package:timezone/data/latest.dart' as tzdata;
import 'package:zizhuan_core/infra/src/ai/envelope.dart';
import 'package:zizhuan_core/cards/src/cards.dart';
import 'package:zizhuan_core/base/src/clock.dart';
import 'package:zizhuan_core/base/src/ids.dart';
import 'package:zizhuan_core/infra/src/db/database.dart';
import 'package:zizhuan_core/base/src/clauses.dart';
import 'package:zizhuan_core/day/src/day_summary_context.dart';
import 'package:zizhuan_core/day/src/day_summary_jobs.dart';
import 'package:zizhuan_core/day/src/day_summary_runner.dart';
import 'package:zizhuan_core/infra/src/db/store.dart';

import '../people/day_people_runner_test.dart' show FakePeople;
import '../support/fake_task_model.dart';
import '../support/people_source.dart';
import 'package:zizhuan_core/infra/src/jobs/job_queue.dart';
import 'package:zizhuan_core/infra/src/jobs/service_pause.dart';
import 'package:zizhuan_core/assembly/assembly.dart';
import 'package:zizhuan_core/people/src/people_card_collaborator.dart' show recognizeCardPeople;

class FakeSummarizer implements DaySummarizer {
  @override
  bool hasCredentials = true;
  final calls = <DayInput>[];
  final script = <FutureOr<DaySummaryOutcome> Function(DayInput input, Future<void> Function() before)>[];

  @override
  Future<DaySummaryOutcome> summarize(DayInput input, {required Future<void> Function() beforeRequest}) async {
    calls.add(input);
    await beforeRequest();
    final f = script.isEmpty ? null : script.removeAt(0);
    // 默认结果：形状同 checkDaySummary 的输出（出处卡片与版本），没有条目
    return f == null ? DaySummaryOutcome(items: {'v': 1, 'cards': {for (final c in input.cards) c.key: {'id': c.id, 'rev': c.revision}}}, model: 'fake') : await f(input, beforeRequest);
  }
}

void main() {
  setUpAll(tzdata.initializeTimeZones);
  late AppDb db;
  late Store s;
  late FakeClock clock;
  late CardCommands cmd;
  late FakeSummarizer fake;
  late DaySummaryRunner runner;
  const day = '2026-11-14';

  /// 把时钟拨到上海 11/[d] 的 h:m。
  void at(int h, [int m = 0, int d = 14]) => clock.ms = DateTime.utc(2026, 11, d, h, m).subtract(const Duration(hours: 8)).millisecondsSinceEpoch;
  /// 不要认人的卡（用户选了只保存原文）：整理不用等认人，改了之后也一样。
  Future<String> write(String text) => cmd.writeCard(text, autoAnalyze: false);
  Future<List<Row>> summaryJobs() => s.q("SELECT state, stage, last_error_class FROM processing_jobs WHERE kind='day_summary' ORDER BY rowid");
  Future<Row?> summary([String d = day]) async => (await s.q('SELECT * FROM day_summaries WHERE logical_date=?', [d])).firstOrNull;
  Future<bool> dirty([String d = day]) async => (await s.q('SELECT 1 FROM settings WHERE name=?', ['$dayDirtyPrefix$d'])).isNotEmpty;
  Future<void> drain() async {
    while (await runner.runNext() != null) {}
  }

  setUp(() {
    db = assembledDb(NativeDatabase.memory());
    clock = FakeClock(0);
    at(11, 30);
    s = assembledStore(db, clock, newId: sequentialIds('d'));
    cmd = cardCommands(s);
    fake = FakeSummarizer();
    runner = DaySummaryRunner(s, fake);
  });
  tearDown(() => db.close());

  test('时间条件：满 1 小时，或改动之后经过 12/17/23 点', () {
    int t(int h, [int m = 0]) => DateTime.utc(2026, 11, 14, h, m).subtract(const Duration(hours: 8)).millisecondsSinceEpoch;
    final cps = dayCheckpoints(day, 'Asia/Shanghai');
    expect(cps, [t(12), t(17), t(23)]);
    expect(dayTimeDue(t(11, 30), t(11, 59), cps), isFalse);
    expect(dayTimeDue(t(11, 30), t(12), cps), isTrue); // 时间点
    expect(dayTimeDue(t(12, 20), t(13, 19), cps), isFalse);
    expect(dayTimeDue(t(12, 20), t(13, 20), cps), isTrue); // 满 1 小时
    expect(dayTimeDue(t(16, 30), t(17), cps), isTrue);
    expect(dayTimeDue(t(17), t(17, 30), cps), isFalse); // 正好在时间点上改的，要等下一个条件
  });

  test('没有新改动绝不调用：跨过时间点、第二天、换模型设置都不调用', () async {
    await write('上午九点去图书馆，改了综述。');
    at(11, 59);
    await drain();
    expect(fake.calls, isEmpty);
    at(12);
    await drain();
    expect(fake.calls, hasLength(1));
    expect((await summary())!['source_hash'], fake.calls.single.hash);
    expect(await dirty(), isFalse);
    await s.x("INSERT INTO settings(name,value_json) VALUES ('model_config','{\"model\":\"x\"}')");
    for (final (h, d) in [(17, 14), (23, 14), (12, 15), (23, 21)]) {
      at(h, 0, d);
      await drain();
    }
    expect(fake.calls, hasLength(1));
  });

  test('改正文、删除都会重新整理；物理清除不标记', () async {
    final c = await write('上午九点去图书馆。');
    at(12);
    await drain();
    at(13);
    await cmd.editCard(c, '上午九点去图书馆，改了综述。', expectedRevision: 1);
    await cmd.editCard(c, '上午九点去图书馆，改了综述。', expectedRevision: 2); // 正文相同：命令直接返回，不改时刻
    at(13, 59);
    await drain();
    expect(fake.calls, hasLength(1));
    at(14);
    await drain();
    expect(fake.calls, hasLength(2));
    await write('下午去打球。');
    at(14, 10);
    final gone = await write('这张写错了。');
    await cmd.deleteCard(gone);
    at(15, 10);
    await drain();
    expect(fake.calls, hasLength(3));
    expect(fake.calls.last.cards.map((x) => x.text), ['上午九点去图书馆，改了综述。', '下午去打球。']);
    await cmd.purgeCard(gone);
    expect(await dirty(), isFalse);
    at(23, 30);
    await drain();
    expect(fake.calls, hasLength(3));
  });

  test('删了又恢复：内容与上次整理时相同，清掉标记、不调用', () async {
    final c = await write('上午去医院。');
    at(12);
    await drain();
    at(12, 10);
    await cmd.deleteCard(c);
    await cmd.restoreCard(c);
    expect(await dirty(), isTrue);
    at(13, 30);
    await drain();
    expect(fake.calls, hasLength(1));
    expect(await dirty(), isFalse);
  });

  test('改输入时间移到别的日子：两天都标记；原来那天没卡了就删结果、不调用', () async {
    final c = await write('晚上看电影。');
    at(12);
    await drain();
    expect(await summary(), isNotNull);
    at(12, 30);
    await cmd.editInputTime(c, DateTime.utc(2026, 11, 13, 12).millisecondsSinceEpoch, expectedRevision: 1); // 上海 11/13 20:00
    expect([await dirty(), await dirty('2026-11-13')], [isTrue, isTrue]);
    at(13, 30);
    await drain();
    expect(await summary(), isNull);
    expect(await dirty(), isFalse);
    expect(fake.calls.map((x) => x.date), [day, '2026-11-13']);
  });

  test('关掉 App 八天后再打开：待整理标记还在，照样整理', () async {
    await write('上午去医院。');
    at(10, 0, 22);
    await drain();
    expect(fake.calls.single.date, day);
  });

  test('排队之后又改了：任务作废，新改动重新等；请求途中改了：不发布过期快照（v2），任务按内容已变结束，日期仍待整理', () async {
    final c = await write('上午去医院。');
    at(12);
    await enqueueDaySummaries(s);
    await cmd.editCard(c, '上午去医院，开了药。', expectedRevision: 1);
    await drain();
    expect(fake.calls, isEmpty);
    expect((await summaryJobs()).single['state'], 'cancelled');
    at(13);
    fake.script.add((input, _) async {
      await cmd.editCard(c, '上午去医院，开了药，然后吃饭。', expectedRevision: 2);
      return DaySummaryOutcome(items: const {'v': 1}, model: 'fake');
    });
    await drain();
    expect(fake.calls, hasLength(1));
    expect(await summary(), isNull);
    expect([for (final j in await summaryJobs()) (j['state'], j['last_error_class'])].last, ('cancelled', 'content_changed'));
    expect(await dirty(), isTrue);
    at(14);
    await drain();
    expect(fake.calls, hasLength(2));
    expect(await dirty(), isFalse);
  });

  test('重新整理：同指纹已整理过也再排一次（v1 升级、v2 有 warning 时用）；写的是 v2', () async {
    await write('上午去医院。');
    at(12);
    await drain();
    expect([fake.calls.length, await dirty()], [1, false]);
    expect(jsonDecode((await summary())!['items_json'] as String), containsPair('v', 2));
    expect(await forceDaySummary(s, day), 1);
    await drain();
    expect([fake.calls.length, await dirty()], [2, false]);
    expect((await s.q('SELECT COUNT(*) AS n FROM day_publishes')).single['n'], 2);
  });

  test('租约丢了：不发布', () async {
    await write('上午去医院。');
    at(12);
    fake.script.add((input, before) async {
      await s.x("UPDATE processing_jobs SET lease_token='other' WHERE kind='day_summary'");
      await before();
      return DaySummaryOutcome(items: const {'v': 1}, model: 'fake');
    });
    expect(await runner.runNext(), JobRunResult.lost);
    expect(await summary(), isNull);
  });

  test('失败：badRequest 直接 dead、不再自动排；手动重试绕过 dead；暂时性错误退避', () async {
    await write('上午去医院。');
    at(12);
    fake.script.add((_, _) => const DaySummaryOutcome(error: ProviderErrorKind.badRequest));
    await drain();
    expect((await summaryJobs()).single['state'], 'dead');
    at(18);
    await drain();
    expect(fake.calls, hasLength(1));
    expect(await enqueueDaySummaries(s, manual: day), 1);
    fake.script.add((_, _) => const DaySummaryOutcome(error: ProviderErrorKind.unavailable));
    await drain();
    expect((await summaryJobs()).last['state'], 'retry_wait');
    at(18, 1);
    await drain();
    expect(fake.calls, hasLength(3));
    expect(await summary(), isNotNull);
  });

  test('失败：程序本身出错记成 internal 并带原因（不冒充网络错误），照常退避', () async {
    await write('上午去医院。');
    at(12);
    fake.script.add((_, _) async => throw StateError('坏数据'));
    await drain();
    final j = (await summaryJobs()).single;
    expect([j['state'], j['last_error_class']], ['retry_wait', 'internal: StateError: Bad state: 坏数据']);
  });

  test('失败：退避中手动重试立即重跑，不另排任务', () async {
    await write('上午去医院。');
    at(12);
    fake.script.add((_, _) => const DaySummaryOutcome(error: ProviderErrorKind.network));
    await drain();
    expect((await summaryJobs()).single['state'], 'retry_wait');
    await drain();
    expect(fake.calls, hasLength(1));
    expect(await enqueueDaySummaries(s, manual: day), 1);
    await drain();
    expect([fake.calls.length, (await summaryJobs()).length], [2, 1]);
    expect(await summary(), isNotNull);
  });

  test('没有密钥：等待；保存密钥（resume）后继续；服务暂停时不领取', () async {
    await write('上午去医院。');
    at(12);
    fake.hasCredentials = false;
    await drain();
    expect((await summaryJobs()).single['state'], 'waiting_dependency');
    fake.hasCredentials = true;
    await s.x("INSERT INTO settings(name,value_json) VALUES ('$pausedSetting','{}')");
    await resumeModelService(s);
    await s.x("INSERT INTO settings(name,value_json) VALUES ('$pausedSetting','{}')");
    await drain();
    expect(fake.calls, isEmpty);
    await resumeModelService(s);
    await drain();
    expect(fake.calls, hasLength(1));
  });

  test('保存识别服务（resume，2026-12-12）：退避中的整理马上再试；因服务出错放弃的整理改成取消，按正常规则重新排上', () async {
    await write('上午去医院。');
    at(12);
    fake.script.add((_, _) => const DaySummaryOutcome(error: ProviderErrorKind.modelUnavailable));
    await drain();
    expect((await s.q("SELECT state, last_error_class FROM processing_jobs WHERE kind='day_summary'")).single,
        {'state': 'retry_wait', 'last_error_class': 'modelUnavailable'});
    await resumeModelService(s);
    expect((await s.q("SELECT next_attempt_utc_ms FROM processing_jobs WHERE kind='day_summary'")).single['next_attempt_utc_ms'], clock.ms);
    await s.x("UPDATE processing_jobs SET state='dead', next_attempt_utc_ms=NULL WHERE kind='day_summary'"); // 退避用完
    await drain();
    expect(fake.calls, hasLength(1), reason: '同一份内容放弃过，不再自动排');
    await resumeModelService(s);
    expect((await summaryJobs()).single, containsPair('state', 'cancelled'));
    await drain();
    expect([fake.calls, await summary()], [hasLength(2), isNotNull]);
  });

  group('先等认人再整理', () {
    Future<Map<String, Object?>> job() async =>
        (await s.q("SELECT state, last_error_class, next_attempt_utc_ms, attempt FROM processing_jobs WHERE kind='day_summary' ORDER BY rowid DESC LIMIT 1")).single;
    Future<List<Row>> waits() => s.q('SELECT logical_date, since_utc_ms FROM day_summary_waits');
    Future<List<Object?>> peopleJobs() async =>
        [for (final r in await s.q("SELECT state FROM processing_jobs WHERE kind='day_people' ORDER BY rowid")) r['state']];
    Matcher waitingUntil(int ms) => allOf(
        containsPair('state', 'retry_wait'), containsPair('last_error_class', dayPeopleWaitError), containsPair('next_attempt_utc_ms', ms));

    test('有要认的卡：先排认人、整理进入等待（不算失败）；认完马上整理，用上认出来的人', () async {
      await cmd.writeCard('上午和小郝去医院。');
      at(12, 30);
      expect(await runner.runNext(), JobRunResult.waiting);
      expect(fake.calls, isEmpty);
      final before = await job();
      expect(before, waitingUntil(clock.ms + dayPeopleWaitMs));
      expect(await peopleJobs(), ['queued']);
      await drain();
      expect(fake.calls, isEmpty);
      expect(await dayPeopleRunner(s, FakePeople()).runNext(), JobRunResult.done);
      await drain();
      expect([for (final p in fake.calls.single.people) p.name], ['小郝']);
      expect([fake.calls.single.recognizing, (await job())['state'], (await job())['attempt']], [0, 'done', before['attempt']]);
      expect([await waits(), await dirty()], [isEmpty, isFalse]);
    });

    test('认人在出错重试（服务不可用等）：不等它，直接整理，标出人物可能不全（2026-12-12）', () async {
      await cmd.writeCard('上午和小郝去医院。');
      at(12, 30);
      expect(await runner.runNext(), JobRunResult.waiting);
      await s.x("UPDATE processing_jobs SET state='retry_wait', last_error_class='unavailable', attempt=1, next_attempt_utc_ms=? WHERE kind='day_people'",
          [clock.ms + 3600000]);
      expect(await enqueueDaySummaries(s, manual: day), 1);
      await drain();
      expect([fake.calls.single.recognizing, (await job())['state']], [1, 'done']);
    });

    test('"现在整理"也等，反复点、重启都不重新计时；到截止时间照样整理，并标出人物可能不全', () async {
      await cmd.writeCard('上午和小郝去医院。');
      at(11, 40);
      expect(await enqueueDaySummaries(s, manual: day), 1);
      await drain();
      final until = clock.ms + dayPeopleWaitMs;
      expect(await job(), waitingUntil(until));
      for (final (h, m) in [(12, 0), (13, 0), (13, 39)]) {
        at(h, m);
        expect(await enqueueDaySummaries(s, manual: day), 1);
        await DaySummaryRunner(s, fake).runNext();
        expect(await job(), waitingUntil(until), reason: '$h:$m');
      }
      expect(fake.calls, isEmpty);
      expect(await peopleJobs(), ['queued'], reason: '认人任务只有一个');
      at(13, 40);
      await drain();
      expect(fake.calls.single.recognizing, 1);
      expect(await waits(), isEmpty);
    });

    test('等待中又写了卡：原来的任务作废；新内容重新计时', () async {
      await cmd.writeCard('上午和小郝去医院。');
      at(12);
      await drain();
      expect(await job(), waitingUntil(clock.ms + dayPeopleWaitMs));
      at(13);
      await cmd.writeCard('下午和小郝喝咖啡。');
      expect(await enqueueDaySummaries(s, manual: day), 1); // 提前领取旧任务：内容已变
      await drain();
      expect(await job(), allOf(containsPair('state', 'cancelled'), containsPair('last_error_class', 'content_changed')));
      at(14);
      await drain();
      expect(await job(), waitingUntil(clock.ms + dayPeopleWaitMs));
      expect(await waits(), [{'logical_date': day, 'since_utc_ms': clock.ms}]);
      expect(fake.calls, isEmpty);
    });

    test('写了"他""她"的日子：认完人还要等认清指谁，看完马上整理', () async {
      await cmd.writeCard('上午和小郝去医院，他说没事。');
      at(12, 30);
      expect(await runner.runNext(), JobRunResult.waiting);
      expect(await dayPeopleRunner(s, FakePeople()).runNext(), JobRunResult.done);
      await drain();
      expect(fake.calls, isEmpty);
      final who = FakeTaskModel()..replies.add((error: null, raw: {'who': [{'n': 1, 'ref': '小郝'}]}));
      expect(await dayPronounsRunner(s, who).runNext(), JobRunResult.done);
      await drain();
      expect(fake.calls.single.clauses.last.shown, contains('他〔小郝〕说没事'));
    });

    test('一天分几批认：有整理在等就马上排下一批（不等到期），全部认完才整理', () async {
      for (var i = 0; i < 11; i++) {
        await cmd.writeCard('第$i次见到小郝。');
      }
      at(11, 35); // 认人和整理都还没到期
      await enqueueDaySummaries(s, manual: day);
      await drain();
      final people = dayPeopleRunner(s, FakePeople());
      expect(await people.runNext(), JobRunResult.done);
      expect(await peopleJobs(), ['done', 'queued']);
      await drain();
      expect(fake.calls, isEmpty);
      expect(await people.runNext(), JobRunResult.done);
      expect(await peopleJobs(), ['done', 'done']);
      await drain();
      expect([fake.calls.single.cards.length, fake.calls.single.recognizing], [11, 0]);
    });

    test('没有整理在等：一批认完不提前排下一批，也不动整理', () async {
      final ids = [for (var i = 0; i < 11; i++) await cmd.writeCard('第$i次见到小郝。')];
      await recognizeCardPeople(s, ids.first);
      expect(await dayPeopleRunner(s, FakePeople()).runNext(), JobRunResult.done);
      expect(await peopleJobs(), ['done']);
      expect(await summaryJobs(), isEmpty);
      await drain();
      expect(fake.calls, isEmpty);
    });

    test('暂停、失败封顶、服务失败的卡不挡整理', () async {
      final ids = [for (var i = 0; i < 3; i++) await cmd.writeCard('第$i次见到小郝。')];
      await s.x('UPDATE card_people_state SET paused=1 WHERE card_id=?', [ids[0]]);
      await s.x("UPDATE card_people_state SET failed_generation=generation, failures=3, last_error='missing' WHERE card_id=?", [ids[1]]);
      await s.x("UPDATE card_people_state SET failed_generation=generation, service_failed=1, last_error='badRequest' WHERE card_id=?", [ids[2]]);
      at(12);
      await drain();
      expect([fake.calls.length, await peopleJobs()], [1, isEmpty]);
    });

    test('认人认不出来（失败封顶）：每次失败都接着重试，到顶后照样整理，不必等满 2 小时', () async {
      await cmd.writeCard('上午和小郝去医院。');
      at(12);
      await drain();
      final model = FakePeople();
      for (var i = 0; i < 6; i++) {
        model.replies.add((ids) => {'cards': 'bad'}); // 每个批次连同返修各用掉一次
      }
      final people = dayPeopleRunner(s, model);
      for (var i = 0; i < 3; i++) {
        await drain();
        expect(fake.calls, isEmpty);
        expect(await people.runNext(), JobRunResult.dead);
      }
      await drain();
      expect(fake.calls, hasLength(1));
      expect(model.requests, hasLength(6));
    });

    test('请求前没有密钥：先等密钥，不排认人', () async {
      await cmd.writeCard('上午和小郝去医院。');
      at(12);
      fake.hasCredentials = false;
      await drain();
      expect((await job())['last_error_class'], 'credentials');
      expect([await peopleJobs(), await waits()], [isEmpty, isEmpty]);
    });
  });

  test('快照：小句编号与位置、人物名单（待确认的同名称呼按卡片分开）、user 消息', () async {
    for (final (i, t) in ['中午和小王吃饭。', '晚上小王打电话来。'].indexed) {
      at(11, 30 + i);
      await publishSource(s, await cmd.writeCard(t), extraction(t, [person('p1', '小王')], [[mention('p1', 'participant')]]));
    }
    at(0, 40, 15);
    await cmd.writeCard('今天挺累的……早点睡吧\n\n明天 8.30 开组会。', autoAnalyze: false);
    final input = (await readDayInput(s, day))!;
    expect([for (final p in input.people) (p.id, p.name, p.pendingIn)], [('P1', '小王', 'c1'), ('P2', '小王', 'c2')]);
    expect([for (final x in input.clauses.where((x) => x.card == 'c3')) (x.id, x.text)],
        [('c3.1', '今天挺累的……'), ('c3.2', '早点睡吧\n\n'), ('c3.3', '明天 8.30 开组会。')]);
    final msg = input.userMessage();
    expect(msg, contains('P1 小王（c1 待确认）\nP2 小王（c2 待确认）'));
    expect(msg, contains('[c3] 记录于 次日 00:40\nc3.1 今天挺累的……\nc3.2 早点睡吧\nc3.3 明天 8.30 开组会。'));
  });

  test('切小句：连续标点算一处、半角点不切、只有空白的片段丢掉', () {
    String cut(String t) => [for (final (a, b) in splitClauses(t)) t.substring(a, b)].join('|');
    expect(cut('上午九点去图书馆，改了综述。'), '上午九点去图书馆，|改了综述。');
    expect(cut('跑了 3.5 公里！？好累'), '跑了 3.5 公里！？|好累');
    expect(cut('第一行\n第二行'), '第一行\n|第二行');
    expect(cut('  '), '');
  });
}
