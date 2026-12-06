// 想法任务的调度与执行（docs/thoughts-plan.md §4、§5 T4c）：四种入队、两个一天任务互不影响、过期快照不发布、
// 请求期间的人工结果保留、额度与返修预算、模型输入只有卡片快照。
import 'package:drift/native.dart';
import 'package:test/test.dart';
import 'package:timezone/data/latest.dart' as tzdata;
import 'package:zizhuan_core/assembly/assembly.dart';
import 'package:zizhuan_core/base/src/clock.dart';
import 'package:zizhuan_core/base/src/ids.dart';
import 'package:zizhuan_core/cards/src/cards.dart';
import 'package:zizhuan_core/infra/src/ai/envelope.dart';
import 'package:zizhuan_core/infra/src/ai/model_call.dart';
import 'package:zizhuan_core/infra/src/db/database.dart';
import 'package:zizhuan_core/infra/src/db/store.dart';
import 'package:zizhuan_core/infra/src/jobs/job_queue.dart';
import 'package:zizhuan_core/infra/src/jobs/service_pause.dart';
import 'package:zizhuan_core/thoughts/src/ai/day_thoughts_model.dart';
import 'package:zizhuan_core/thoughts/src/commands/thoughts.dart';
import 'package:zizhuan_core/thoughts/src/jobs/day_thoughts_jobs.dart';
import 'package:zizhuan_core/thoughts/src/jobs/day_thoughts_runner.dart';

class FakeThoughtsModel implements DayThoughtsModel {
  final replies = <ModelReply>[];
  final calls = <List<Map<String, Object?>>>[];
  Future<void> Function()? during; // 请求发出之后、返回之前做的事（模拟这期间用户或卡片的变化）
  @override
  bool hasCredentials = true;
  @override
  String get model => 'fake-model';

  @override
  Future<ModelReply> request(List<Map<String, Object?>> messages, {required Future<void> Function() beforeRequest}) async {
    await beforeRequest();
    calls.add(messages);
    if (during case final f?) await f();
    return replies.removeAt(0);
  }
}

ModelReply thoughts(List<(String, String)> spans) => (error: null, raw: {'thoughts': [for (final (a, b) in spans) {'from': a, 'to': b}]});

void main() {
  setUpAll(tzdata.initializeTimeZones);
  late AppDb db;
  late Store s;
  late FakeClock clock;
  late CardCommands cards;
  late FakeThoughtsModel fake;
  late DayThoughtsRunner runner;

  setUp(() {
    db = assembledDb(NativeDatabase.memory());
    clock = FakeClock(DateTime.utc(2026, 11, 28, 1).millisecondsSinceEpoch); // 上海 09:00
    s = assembledStore(db, clock, newId: sequentialIds('r'));
    cards = cardCommands(s);
    fake = FakeThoughtsModel();
    runner = DayThoughtsRunner(s, fake);
  });
  tearDown(() => db.close());

  Future<String> date(String card) async => (await s.q('SELECT record_date FROM cards WHERE id=?', [card])).single['record_date'] as String;
  Future<List<Row>> jobs() => s.q("SELECT state, stage, attempt, repair_used, last_error_class, next_attempt_utc_ms FROM processing_jobs WHERE kind='day_thoughts' ORDER BY rowid");
  Future<Row?> day(String d) async => (await s.q('SELECT * FROM thought_days WHERE logical_date=?', [d])).firstOrNull;
  Future<List<Row>> open() => s.q("SELECT * FROM thought_candidates WHERE state='open' ORDER BY span_start");
  void later() => clock.advance(const Duration(hours: 1, minutes: 1));

  group('入队', () {
    test('自动：改动满 1 小时才排；跑完写候选、记成功指纹、清标记；内容再变才重跑', () async {
      final c = await cards.writeCard('今天跑步。坚持比速度重要。', autoAnalyze: false), d = await date(c);
      expect(await runner.runNext(), isNull);
      later();
      fake.replies.add(thoughts([('c1.2', 'c1.2')]));
      expect(await runner.runNext(), JobRunResult.done);
      expect([for (final r in await open()) (r['span_start'], r['span_end'], r['whole_card'])], [(5, 13, 0)]);
      expect((await day(d))!, allOf(containsPair('dirty_utc_ms', null), containsPair('candidates', 1),
          containsPair('prompt_version', 'day_thoughts_v2'), containsPair('model', 'fake-model')));
      later();
      expect(await runner.runNext(), isNull); // 没有新改动
      await cards.editCard(c, '今天跑步。', expectedRevision: 1);
      await cards.editCard(c, '今天跑步。坚持比速度重要。', expectedRevision: 2); // 文字改回来了，但 revision 变了：内容指纹不同
      later();
      fake.replies.add(thoughts([('c1.2', 'c1.2')]));
      expect(await runner.runNext(), JobRunResult.done);
      expect(fake.calls, hasLength(2));
      expect([for (final r in await open()) r['card_revision']], [3]);
    });

    test('零候选记成功；同指纹不再自动重跑', () async {
      final c = await cards.writeCard('好累。', autoAnalyze: false), d = await date(c);
      later();
      fake.replies.add(thoughts([]));
      expect(await runner.runNext(), JobRunResult.done);
      expect((await day(d))!, allOf(containsPair('candidates', 0), containsPair('done_hash', isNotNull)));
      await s.x('UPDATE thought_days SET dirty_utc_ms=? WHERE logical_date=?', [s.now, d]); // 标记了但内容没变
      later();
      expect(await runner.runNext(), isNull);
      expect((await day(d))!['dirty_utc_ms'], isNull);
      expect(fake.calls, hasLength(1));
    });

    test('强制重跑绕过同指纹成功；历史补处理不依赖改动标记、跳过已按当前内容成功的', () async {
      final c = await cards.writeCard('想通了。', autoAnalyze: false), d = await date(c);
      later();
      fake.replies.add(thoughts([]));
      await runner.runNext();
      expect(await rerunDayThoughts(s, d), isTrue);
      fake.replies.add(thoughts([('c1.1', 'c1.1')]));
      expect(await runner.runNext(), JobRunResult.done);
      expect(await open(), hasLength(1));
      expect(await backfillDayThoughts(s, [d, '2020-01-01']), 0);
      await s.x('UPDATE thought_days SET done_hash=NULL, done_utc_ms=NULL, dirty_utc_ms=NULL WHERE logical_date=?', [d]);
      expect(await backfillDayThoughts(s, [d]), 1);
      expect(await rerunDayThoughts(s, '2020-01-01'), isFalse); // 没有卡片
    });

    test('同内容失败到底不自动反复新建；内容变了才重排；退避中的旧指纹任务被新内容淘汰', () async {
      final c = await cards.writeCard('一句。', autoAnalyze: false);
      later();
      fake.replies.add((error: ProviderErrorKind.badRequest, raw: null));
      expect(await runner.runNext(), JobRunResult.dead);
      later();
      expect(await runner.runNext(), isNull);
      await cards.editCard(c, '一句话。', expectedRevision: 1);
      later();
      fake.replies.add((error: ProviderErrorKind.timeout, raw: null));
      expect(await runner.runNext(), JobRunResult.retry);
      await cards.editCard(c, '一句新话。', expectedRevision: 2);
      later();
      await enqueueDayThoughts(s);
      final js = await jobs();
      expect([for (final j in js) j['state']], ['dead', 'cancelled', 'queued']);
      expect(js[1]['last_error_class'], 'content_changed');
    });
  });

  test('两个一天任务互不影响：想法做完不动全天整理的改动标记与任务', () async {
    final c = await cards.writeCard('写一句。', autoAnalyze: false), d = await date(c);
    later();
    fake.replies.add(thoughts([]));
    await runner.runNext();
    expect(await s.q('SELECT 1 FROM settings WHERE name=?', ['day_dirty:$d']), hasLength(1));
    expect(await s.q("SELECT 1 FROM processing_jobs WHERE kind='day_summary'"), isEmpty);
  });

  group('过期快照不发布', () {
    test('排队之后改了卡：领到就作废，标记留着', () async {
      final c = await cards.writeCard('原文。', autoAnalyze: false), d = await date(c);
      later();
      await enqueueDayThoughts(s);
      await cards.editCard(c, '改过的原文。', expectedRevision: 1);
      expect(await runner.runNext(), JobRunResult.superseded);
      expect(fake.calls, isEmpty);
      expect((await day(d))!['dirty_utc_ms'], isNotNull);
    });

    test('请求期间改卡、删卡、移到别的日子：都不发布', () async {
      for (final change in ['edit', 'delete', 'move']) {
        final c = await cards.writeCard('请求期间会变的卡片$change。', autoAnalyze: false);
        later();
        fake.during = () async {
          final input = (await s.q('SELECT input_utc_ms FROM cards WHERE id=?', [c])).single['input_utc_ms'] as int;
          switch (change) {
            case 'edit':
              await cards.editCard(c, '变了。', expectedRevision: 1);
            case 'delete':
              await cards.deleteCard(c);
            default:
              await cards.editInputTime(c, input - 2 * 86400000, expectedRevision: 1);
          }
        };
        fake.replies.add(thoughts([('c1.1', 'c1.1')]));
        expect(await runner.runNext(), JobRunResult.superseded, reason: change);
        expect(await s.q('SELECT 1 FROM thought_candidates'), isEmpty, reason: change);
        fake.during = null;
        await s.x("UPDATE processing_jobs SET state='cancelled' WHERE kind='day_thoughts' AND state IN ('queued','retry_wait')");
        await s.x('UPDATE thought_days SET dirty_utc_ms=NULL');
      }
    });

    test('请求期间失去租约：不发布', () async {
      await cards.writeCard('一句想法。', autoAnalyze: false);
      later();
      fake.during = () => s.x("UPDATE processing_jobs SET lease_token='someone-else' WHERE kind='day_thoughts'");
      fake.replies.add(thoughts([('c1.1', 'c1.1')]));
      expect(await runner.runNext(), JobRunResult.lost);
      expect(await s.q('SELECT 1 FROM thought_candidates'), isEmpty);
    });
  });

  test('请求期间用户拒绝 / 收下 / 手动存：发布保留人工结果，不重新出现', () async {
    final c = await cards.writeCard('甲想法。乙想法。丙想法。', autoAnalyze: false), d = await date(c);
    later();
    fake.replies.add(thoughts([('c1.1', 'c1.1'), ('c1.2', 'c1.2')]));
    await runner.runNext();
    final [a, b] = await open();
    final t = ThoughtCommands(s);
    expect(await rerunDayThoughts(s, d), isTrue);
    fake.during = () async {
      await t.reject(a['id'] as String, expectedRevision: 1);
      await t.accept(b['id'] as String, expectedRevision: 1);
      await t.saveFromCard(c, cardRevision: 1, start: 8, end: 12);
    };
    fake.replies.add(thoughts([('c1.1', 'c1.1'), ('c1.2', 'c1.2'), ('c1.3', 'c1.3')]));
    expect(await runner.runNext(), JobRunResult.done);
    expect(await open(), isEmpty);
    expect([for (final r in await s.q('SELECT state FROM thought_candidates ORDER BY span_start')) r['state']], ['rejected', 'accepted']);
  });

  test('额度用完：不发请求、不计失败次数，次日零点再试；返修也算额度', () async {
    final c = await cards.writeCard('想法。', autoAnalyze: false);
    final today = (await s.q('SELECT record_date FROM cards WHERE id=?', [c])).single['record_date'];
    await s.x("INSERT INTO settings(name,value_json) VALUES (?, '60')", ['day_thoughts_requests:$today']);
    later();
    expect(await runner.runNext(), JobRunResult.waiting);
    expect(fake.calls, isEmpty);
    final j = (await jobs()).single;
    expect(j, allOf(containsPair('state', 'retry_wait'), containsPair('attempt', 0), containsPair('last_error_class', 'quota')));
    expect(j['next_attempt_utc_ms'], DateTime.utc(2026, 11, 28, 16).millisecondsSinceEpoch); // 北京次日零点
    await s.x("UPDATE settings SET value_json='59' WHERE name=?", ['day_thoughts_requests:$today']);
    await s.x("UPDATE processing_jobs SET next_attempt_utc_ms=0 WHERE kind='day_thoughts'");
    fake.replies.add((error: null, raw: '不是对象'));
    expect(await runner.runNext(), JobRunResult.waiting); // 主请求用掉最后一次，返修等额度
    expect(fake.calls, hasLength(1));
  });

  test('返修等额度：不扣返修预算，次日照样能返修', () async {
    final c = await cards.writeCard('想法。', autoAnalyze: false);
    final today = (await s.q('SELECT record_date FROM cards WHERE id=?', [c])).single['record_date'];
    await s.x("INSERT INTO settings(name,value_json) VALUES (?, '59')", ['day_thoughts_requests:$today']);
    later();
    fake.replies.add((error: null, raw: {'thoughts': 'x'}));
    expect(await runner.runNext(), JobRunResult.waiting); // 主请求用掉最后一次，返修等额度
    expect(fake.calls, hasLength(1));
    expect((await jobs()).single, allOf(containsPair('state', 'retry_wait'), containsPair('repair_used', 0), containsPair('last_error_class', 'quota')));
    clock.advance(const Duration(days: 1)); // 次日：额度重新计
    fake.replies.addAll([(error: null, raw: {'thoughts': 'y'}), thoughts([])]);
    expect(await runner.runNext(), JobRunResult.done);
    expect(fake.calls, hasLength(3), reason: '次日主请求 + 一次返修');
    expect((await jobs()).single, allOf(containsPair('state', 'done'), containsPair('repair_used', 1)));
  });

  test('认证失败：写共享暂停标记，别的日期不再领取、不再耗额度；恢复识别服务后一起继续', () async {
    await cards.writeCard('今天的想法。', autoAnalyze: false);
    await cards.writeCard('前天的想法。', autoAnalyze: false, inputUtcMs: s.now - 2 * 86400000);
    later();
    fake.replies.add((error: ProviderErrorKind.auth, raw: null));
    expect(await runner.runNext(), JobRunResult.waiting);
    expect(await servicePaused(s), isTrue);
    expect(await runner.runNext(), isNull, reason: '服务暂停：另一天的任务不领取');
    expect(fake.calls, hasLength(1));
    await resumeModelService(s);
    fake.replies.addAll([thoughts([]), thoughts([])]);
    expect(await runner.runNext(), JobRunResult.done);
    expect(await runner.runNext(), JobRunResult.done);
    expect([for (final j in await jobs()) j['state']], everyElement('done'));
  });

  test('返修只有一次，跨重试不重置', () async {
    await cards.writeCard('想法。', autoAnalyze: false);
    later();
    fake.replies.addAll([(error: null, raw: {'thoughts': 'x'}), (error: null, raw: {'thoughts': 'y'})]);
    expect(await runner.runNext(), JobRunResult.retry);
    expect(fake.calls, hasLength(2));
    expect((await jobs()).single, allOf(containsPair('repair_used', 1), containsPair('attempt', 1)));
    await s.x("UPDATE processing_jobs SET next_attempt_utc_ms=0 WHERE kind='day_thoughts'");
    fake.replies.add((error: null, raw: {'thoughts': 'z'}));
    expect(await runner.runNext(), JobRunResult.retry);
    expect(fake.calls, hasLength(3)); // 这次没有再返修
  });

  test('凭据缺失：等依赖，不发请求；恢复识别服务后被唤醒', () async {
    await cards.writeCard('想法。', autoAnalyze: false);
    later();
    fake.hasCredentials = false;
    expect(await runner.runNext(), JobRunResult.waiting);
    expect((await jobs()).single, allOf(containsPair('state', 'waiting_dependency'), containsPair('last_error_class', 'credentials')));
    expect(fake.calls, isEmpty);
    // 保存密钥后恢复识别服务：想法任务和全天整理、人物资料一起被唤醒（种类清单在装配）
    expect(modelServiceKinds, contains(dayThoughtsKind));
    await resumeModelService(s);
    expect((await jobs()).single, allOf(containsPair('state', 'queued'), containsPair('last_error_class', null)));
    fake.hasCredentials = true;
    fake.replies.add(thoughts([]));
    expect(await runner.runNext(), JobRunResult.done);
  });

  test('挂大事：输入列出进行中的大事，发布时把 AI 挂的写成 source=ai', () async {
    await s.x("INSERT INTO big_events (id,name,note,status,started_date,ended_date,color_argb,sort_order,created_utc_ms,updated_utc_ms) VALUES "
        "('ev','写毕业论文','硕士论文','active','2026-11-01',NULL,4283215696,0,0,0), ('old','搬宿舍','','ended','2026-09-01','2026-09-30',4283215696,1,0,0)");
    runner = dayThoughtsRunner(s, fake); // 装配好的：带大事的读取与挂卡规则
    final c = await cards.writeCard('上午改论文第三章。', autoAnalyze: false);
    later();
    fake.replies.add((error: null, raw: {'thoughts': [], 'links': [{'card': 'c1', 'event': 'E1'}]}));
    expect(await runner.runNext(), JobRunResult.done);
    expect((fake.calls.single.single['content'] as String), startsWith('进行中的大事：\nE1 写毕业论文：硕士论文\n日期：'));
    expect(await s.q('SELECT card_id, big_event_id, source, state, basis_card_revision FROM card_event_links'),
        [{'card_id': c, 'big_event_id': 'ev', 'source': 'ai', 'state': 'linked', 'basis_card_revision': 1}]);
  });

  test('模型输入只有当天卡片快照：不含直接写的想法、触发场景、困难', () async {
    final c = await cards.writeCard('今天的卡片原文。', autoAnalyze: false), d = await date(c);
    final t = ThoughtCommands(s);
    await t.write('直接写的私密想法', logicalDate: d, trigger: '私密触发场景', obstacle: '私密困难');
    final (id, _) = await t.saveFromCard(c, cardRevision: 1, start: 0, end: 2);
    await t.supplement(id, expectedRevision: 1, trigger: '卡片想法的触发场景', obstacle: '卡片想法的困难');
    later();
    fake.replies.add(thoughts([]));
    await runner.runNext();
    final sent = fake.calls.single.map((m) => m['content']).join('\n');
    expect(sent, contains('今天的卡片原文。'));
    for (final secret in ['直接写的私密想法', '私密触发场景', '私密困难', '卡片想法的触发场景', '卡片想法的困难']) {
      expect(sent, isNot(contains(secret)));
    }
  });
}
