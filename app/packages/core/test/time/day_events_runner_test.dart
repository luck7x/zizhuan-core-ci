// 挂大事任务（2026-12-11 从想法任务拆出）：没有进行中的大事不调模型；改动到期才排；发布写 source=ai、记成功指纹、清标记；
// 卡片改过后 AI 不再挂的旧关联删掉、用户挂的不动；排队后改了卡作废；凭据缺失等依赖；返修只有一次；输出的数组写成字符串也能解开。
import 'package:drift/native.dart';
import 'package:test/test.dart';
import 'package:timezone/data/latest.dart' as tzdata;
import 'package:zizhuan_core/assembly/assembly.dart';
import 'package:zizhuan_core/base/src/clock.dart';
import 'package:zizhuan_core/base/src/ids.dart';
import 'package:zizhuan_core/cards/src/cards.dart';
import 'package:zizhuan_core/infra/src/ai/model_call.dart';
import 'package:zizhuan_core/infra/src/db/database.dart';
import 'package:zizhuan_core/infra/src/db/store.dart';
import 'package:zizhuan_core/infra/src/jobs/job_queue.dart';
import 'package:zizhuan_core/time/src/ai/day_events_model.dart';
import 'package:zizhuan_core/time/src/jobs/day_events_check.dart';
import 'package:zizhuan_core/time/src/jobs/day_events_input.dart';
import 'package:zizhuan_core/time/src/jobs/day_events_jobs.dart';
import 'package:zizhuan_core/time/src/jobs/day_events_runner.dart';

class FakeEventsModel implements DayEventsModel {
  final replies = <ModelReply>[];
  final calls = <List<Map<String, Object?>>>[];
  @override
  bool hasCredentials = true;
  @override
  String get model => 'fake-model';

  @override
  Future<ModelReply> request(List<Map<String, Object?>> messages, {required Future<void> Function() beforeRequest}) async {
    await beforeRequest();
    calls.add(messages);
    return replies.removeAt(0);
  }
}

ModelReply links(List<(String, String)> l) => (error: null, raw: {'links': [for (final (c, e) in l) {'card': c, 'event': e}]});

void main() {
  setUpAll(tzdata.initializeTimeZones);
  late AppDb db;
  late Store s;
  late FakeClock clock;
  late CardCommands cards;
  late FakeEventsModel fake;
  late DayEventsRunner runner;

  setUp(() {
    db = assembledDb(NativeDatabase.memory());
    clock = FakeClock(DateTime.utc(2026, 11, 28, 1).millisecondsSinceEpoch); // 上海 09:00
    s = assembledStore(db, clock, newId: sequentialIds('r'));
    cards = cardCommands(s);
    fake = FakeEventsModel();
    runner = DayEventsRunner(s, fake);
  });
  tearDown(() => db.close());

  Future<void> addEvents() => s.x("INSERT INTO big_events (id,name,note,status,started_date,ended_date,color_argb,sort_order,created_utc_ms,updated_utc_ms) VALUES "
      "('ev','写毕业论文','硕士论文','active','2026-11-01',NULL,4283215696,0,0,0), ('old','搬宿舍','','ended','2026-09-01','2026-09-30',4283215696,1,0,0)");
  Future<String> date(String card) async => (await s.q('SELECT record_date FROM cards WHERE id=?', [card])).single['record_date'] as String;
  Future<List<Row>> jobs() => s.q("SELECT state, stage, attempt, repair_used, last_error_class FROM processing_jobs WHERE kind='day_events' ORDER BY rowid");
  Future<Row?> day(String d) async => (await s.q('SELECT * FROM event_days WHERE logical_date=?', [d])).firstOrNull;
  Future<List<Row>> linked() => s.q('SELECT card_id, big_event_id, source, state, basis_card_revision FROM card_event_links ORDER BY card_id');
  void later() => clock.advance(const Duration(hours: 1, minutes: 1));

  test('没有进行中的大事：不调用模型，记成功、清标记', () async {
    final c = await cards.writeCard('今天跑步。', autoAnalyze: false), d = await date(c);
    later();
    expect(await runner.runNext(), JobRunResult.done);
    expect(fake.calls, isEmpty);
    expect((await day(d))!, allOf(containsPair('dirty_utc_ms', null), isNot(containsPair('done_hash', null))));
  });

  test('改动满 1 小时才排；输入列出进行中的大事；发布写 source=ai、记成功指纹；内容不变不重跑', () async {
    await addEvents();
    final c = await cards.writeCard('上午改论文第三章。', autoAnalyze: false), d = await date(c);
    expect(await runner.runNext(), isNull);
    later();
    fake.replies.add(links([('c1', 'E1')]));
    expect(await runner.runNext(), JobRunResult.done);
    expect(fake.calls.single.single['content'] as String, startsWith('进行中的大事：\nE1 写毕业论文：硕士论文\n日期：'));
    expect(await linked(), [{'card_id': c, 'big_event_id': 'ev', 'source': 'ai', 'state': 'linked', 'basis_card_revision': 1}]);
    expect((await day(d))!, allOf(containsPair('dirty_utc_ms', null), containsPair('prompt_version', 'day_events_v2'), containsPair('model', 'fake-model')));
    later();
    expect(await runner.runNext(), isNull);
    expect(fake.calls, hasLength(1));
  });

  test('卡片改过、这次 AI 不再挂：AI 以前挂的删掉；用户挂的不动', () async {
    await addEvents();
    final c = await cards.writeCard('上午改论文第三章。', autoAnalyze: false);
    final u = await cards.writeCard('和导师聊论文选题。', autoAnalyze: false);
    later();
    fake.replies.add(links([('c1', 'E1')]));
    await runner.runNext();
    await s.x("INSERT INTO card_event_links (card_id,big_event_id,source,state,basis_card_revision,created_utc_ms,updated_utc_ms) VALUES (?, 'ev', 'user', 'linked', 1, 0, 0)", [u]);
    await cards.editCard(c, '上午帮别人调设备。', expectedRevision: 1);
    later();
    fake.replies.add(links([]));
    expect(await runner.runNext(), JobRunResult.done);
    expect(await linked(), [{'card_id': u, 'big_event_id': 'ev', 'source': 'user', 'state': 'linked', 'basis_card_revision': 1}]);
  });

  test('排队之后改了卡：领到就作废，标记留着', () async {
    await addEvents();
    final c = await cards.writeCard('原文。', autoAnalyze: false), d = await date(c);
    later();
    await enqueueDayEvents(s);
    await cards.editCard(c, '改过的原文。', expectedRevision: 1);
    expect(await runner.runNext(), JobRunResult.superseded);
    expect(fake.calls, isEmpty);
    expect((await day(d))!['dirty_utc_ms'], isNotNull);
  });

  test('凭据缺失：等依赖，不发请求；恢复识别服务后被唤醒', () async {
    await addEvents();
    await cards.writeCard('改论文。', autoAnalyze: false);
    later();
    fake.hasCredentials = false;
    expect(await runner.runNext(), JobRunResult.waiting);
    expect((await jobs()).single, allOf(containsPair('state', 'waiting_dependency'), containsPair('last_error_class', 'credentials')));
    expect(modelServiceKinds, contains(dayEventsKind));
    await resumeModelService(s);
    expect((await jobs()).single, containsPair('state', 'queued'));
  });

  test('返修只有一次，跨重试不重置', () async {
    await addEvents();
    await cards.writeCard('改论文。', autoAnalyze: false);
    later();
    fake.replies.addAll([(error: null, raw: {'links': 1}), (error: null, raw: {'links': 2})]);
    expect(await runner.runNext(), JobRunResult.retry);
    expect(fake.calls, hasLength(2));
    expect((await jobs()).single, allOf(containsPair('repair_used', 1), containsPair('attempt', 1)));
    await s.x("UPDATE processing_jobs SET next_attempt_utc_ms=0 WHERE kind='day_events'");
    fake.replies.add((error: null, raw: {'links': 3}));
    expect(await runner.runNext(), JobRunResult.retry);
    expect(fake.calls, hasLength(3));
  });

  test('校验：数组写成字符串先解开；编号不存在的丢掉；重复的去重；缺 links 当没有', () async {
    await addEvents();
    final c = await cards.writeCard('改论文。', autoAnalyze: false), input = (await readEventDayInput(s, await date(c)))!;
    final r = checkDayEvents({'links': '[{"card":"c1","event":"E1"},{"card":"c1","event":"E1"},{"card":"c9","event":"E1"},{"card":"c1","event":"E7"}]'}, input);
    expect(r.structural, isEmpty);
    expect(r.links, [(cardId: c, cardRevision: 1, eventId: 'ev')]);
    expect(r.dropped, hasLength(2));
    expect(checkDayEvents(<String, Object?>{}, input).links, isEmpty);
    expect(checkDayEvents('不是对象', input).structural, isNotEmpty);
  });
}
