// 按天认人的调度与执行（docs/extraction-retire-plan.md §3.2、§3.3）：到期与批次、逐卡发布、过期结果、返修与缺卡、失败封顶、
// 服务错误与暂停、额度、崩溃后重领、结束通知。模型是假的，正文全部虚构。
import 'dart:async';
import 'dart:typed_data';

import 'package:drift/native.dart';
import 'package:test/test.dart';
import 'package:timezone/data/latest.dart' as tzdata;
import 'package:zizhuan_core/assembly/assembly.dart';
import 'package:zizhuan_core/base/src/clock.dart';
import 'package:zizhuan_core/base/src/ids.dart';
import 'package:zizhuan_core/cards/src/cards.dart';
import 'package:zizhuan_core/cards/src/images.dart';
import 'package:zizhuan_core/infra/src/ai/envelope.dart';
import 'package:zizhuan_core/infra/src/ai/model_call.dart';
import 'package:zizhuan_core/infra/src/db/database.dart';
import 'package:zizhuan_core/infra/src/db/store.dart';
import 'package:zizhuan_core/infra/src/jobs/job_queue.dart';
import 'package:zizhuan_core/infra/src/jobs/request_quota.dart';
import 'package:zizhuan_core/infra/src/jobs/service_pause.dart';
import 'package:zizhuan_core/people/src/ai/day_people_model.dart';
import 'package:zizhuan_core/people/src/pipeline/day_people_jobs.dart';
import 'package:zizhuan_core/people/src/people_card_collaborator.dart' show recognizeCardPeople;
import 'package:zizhuan_core/people/src/pipeline/day_people_runner.dart';
import 'package:zizhuan_core/people/src/projection/card_people_source.dart';

/// 按顺序给出准备好的回复（用完后每张卡都认出"小郝"）；记录每次请求，[during] 在请求途中执行。
class FakePeople implements DayPeopleModel {
  final replies = <Object? Function(List<String> ids)>[], requests = <List<Map<String, Object?>>>[];
  Future<void> Function()? during;
  @override
  bool hasCredentials = true;

  static List<String> idsOf(List<Map<String, Object?>> messages) =>
      [for (final m in RegExp(r'^\[(c\d+)\]', multiLine: true).allMatches(messages.first['content'] as String)) m[1]!];

  @override
  Future<ModelReply> request(List<Map<String, Object?>> messages, {required Future<void> Function() beforeRequest}) async {
    await beforeRequest();
    requests.add(messages);
    await during?.call();
    final reply = replies.isEmpty ? ok : replies.removeAt(0);
    final value = reply(idsOf(messages));
    return value is ProviderErrorKind ? (error: value, raw: null) : (error: null, raw: value);
  }

  static Object ok(List<String> ids) => {
        'cards': [for (final id in ids) {'card': id, 'people': [{'name': '小郝', 'note': '', 'role': 'with', 'kind': 'new'}]}],
      };
}

void main() {
  setUpAll(tzdata.initializeTimeZones);
  late AppDb db;
  late Store s;
  late FakeClock clock;
  late CardCommands cards;
  late FakePeople model;
  late DayPeopleRunner runner;
  late List<String> rebuilt, settled;
  const day = '2026-11-30';
  int at(int hour, [int minute = 0]) => DateTime.utc(2026, 11, 30, hour - 8, minute).millisecondsSinceEpoch; // 上海时间

  setUp(() {
    db = assembledDb(NativeDatabase.memory());
    clock = FakeClock(at(9));
    s = assembledStore(db, clock, newId: sequentialIds('dp'));
    cards = cardCommands(s);
    model = FakePeople();
    rebuilt = [];
    settled = [];
    runner = DayPeopleRunner(s, model, proofText: cards.proofText, rebuild: (_, id) async => rebuilt.add(id), onSettled: (_, d) async => settled.add(d));
  });
  tearDown(() => db.close());

  Future<String> write(String text, {bool urgent = false}) async {
    final id = await cards.writeCard(text, inputUtcMs: clock.ms);
    await s.x('DELETE FROM card_people_state WHERE card_id=?', [id]); // 写卡时自动登记的先清掉，由测试登记（代际从 1 开始）
    await s.tx(() => requestCardPeople(s, id, urgent: urgent));
    return id;
  }

  Future<Row> state(String card) async => (await cardPeopleState(s, card))!;
  Future<List<Row>> jobs() => s.q("SELECT * FROM processing_jobs WHERE kind='day_people' ORDER BY rowid");
  Future<Row> lastJob() async => (await jobs()).last;
  Future<bool> observed(String card) async => (await state(card))['observation_id'] != null;

  group('到期与批次', () {
    test('最后一次提出满 1 分钟才认，或经过 12 / 17 / 23 点；手动的马上；这天要认的一起排', () async {
      final a = await write('上午和小郝开会');
      clock.ms += 50000;
      final b = await write('小郝又来了');
      clock.ms += 59000;
      expect(await enqueueDayPeople(s), 0, reason: '距最后一次提出还不到 1 分钟：还在接着写');
      clock.ms += 1000;
      expect([await runner.runNext(), rebuilt], [JobRunResult.done, [a, b]]);
      expect(model.requests.single.first['content'], isNot(contains('当天别的卡片')));

      clock.ms = at(12) - 20000;
      final c = await write('小郝改了方案');
      clock.ms = at(12) - 1000;
      expect(await enqueueDayPeople(s), 0);
      clock.ms = at(12);
      expect([await enqueueDayPeople(s), await enqueueDayPeople(s)], [1, 0], reason: '过了检查点就到期；已有活动任务就不再排');
      expect(await runner.runNext(), JobRunResult.done);
      expect(model.requests.last.first['content'], contains('当天别的卡片（只供参考，不要输出）：\n[09:00] 上午和小郝开会\n[09:00] 小郝又来了\n\n卡片：\n[c1] 11:59\n小郝改了方案'),
          reason: '写完一张认一张：当天前面的话附上，帮着判断是谁');
      expect(rebuilt.last, c);

      await s.tx(() => requestCardPeople(s, a, urgent: true));
      expect([await runner.runNext(), model.requests.length], [JobRunResult.done, 3]);
      expect([await runner.runNext(), model.requests.length], [null, 3], reason: '没有要认的卡：不请求模型');
    });

    test('手动认人（记录页"认人"）：没有任务就马上排上；任务在退避就提前到现在（2026-12-12：原来点了没动静）', () async {
      final a = await write('上午和小郝开会');
      expect(await recognizeCardPeople(s, a), isTrue);
      expect((await lastJob())['state'], 'queued');
      await s.x("UPDATE processing_jobs SET state='retry_wait', last_error_class='unavailable', attempt=4, next_attempt_utc_ms=? WHERE kind='day_people'",
          [clock.ms + 6 * 3600000]);
      expect(await recognizeCardPeople(s, a), isTrue);
      expect([(await jobs()).length, (await lastJob())['next_attempt_utc_ms']], [1, clock.ms]);
      while (await runner.runNext() != null) {}
      expect(await observed(a), isTrue);
    });

    test('从没失败过的卡也会排上（失败代际为空）；暂停的、删了的、没登记过的不认', () async {
      final a = await write('和小郝吃饭', urgent: true);
      await cards.writeCard('没有登记认人', inputUtcMs: clock.ms, autoAnalyze: false);
      final paused = await write('暂停的卡', urgent: true), deleted = await write('删了的卡', urgent: true);
      await s.tx(() => requestCardPeople(s, paused, paused: true));
      await cards.deleteCard(deleted);
      expect([for (final c in await dayPeopleCards(s, day)) c['id']], [a]);
      expect([await runner.runNext(), rebuilt], [JobRunResult.done, [a]]);
    });

    test('一批最多 10 张、8000 字；超长的单独成批；失败过的每次一张；一个日期同时只有一个任务', () async {
      Row row(int n, {int failures = 0, int length = 10}) => {'id': '$n', 'content': '字' * length, 'failures': failures};
      List<String> pick(List<Row> list) => [for (final c in nextDayPeopleBatch(list)) c['id'] as String];
      expect(pick([for (var i = 1; i <= 12; i++) row(i)]), hasLength(10));
      expect(pick([row(1, length: 5000), row(2, length: 3000), row(3)]), ['1', '2']);
      expect(pick([row(1, length: 9000), row(2)]), ['1']);
      expect(pick([row(1, length: 10), row(2, length: 9000)]), ['1']);
      expect(pick([row(1, failures: 1), row(2), row(3, failures: 2)]), ['2']);
      expect(pick([row(1, failures: 1), row(3, failures: 2)]), ['1']);
      expect(pick([]), isEmpty);

      for (var i = 0; i < 12; i++) {
        clock.ms += 1000;
        await write('第$i张，小郝来了', urgent: true);
      }
      expect([await startDayPeople(s, day), await startDayPeople(s, day), (await jobs()).length], [true, true, 1]);
      expect([await runner.runNext(), rebuilt.length], [JobRunResult.done, 10]);
      expect([await runner.runNext(), rebuilt.length, (await jobs()).length], [JobRunResult.done, 12, 2]);
      expect([await startDayPeople(s, day), settled], [false, [day, day]]);
    });
  });

  group('发布', () {
    test('请求里是人物档案、日期、编号、时间和原文；逐卡写来源、新标识和满足的代际，再重建', () async {
      final a = await write('和小郝吃饭，小郝买单', urgent: true);
      clock.ms += 1000;
      final b = await write('一个人看书', urgent: true);
      model.replies.add((ids) => {'cards': [
            {'card': 'c1', 'people': [{'name': '小郝', 'note': '同事', 'role': 'with', 'kind': 'new'}, {'name': '原文没有', 'note': '', 'role': 'with', 'kind': 'new'}]},
            {'card': 'c2', 'people': []},
          ]});
      expect(await runner.runNext(), JobRunResult.done);
      final msg = model.requests.single.single['content'] as String;
      expect(msg, startsWith('人物档案（用户确认过的人；"和你"等资料是用户自己填的，只作参考）：\n（还没有）\n'));
      expect(msg, endsWith('\n\n日期：$day\n卡片：\n[c1] 09:00\n和小郝吃饭，小郝买单\n\n[c2] 09:00\n一个人看书'));
      final source = (await readCardPeopleContent(s, a, '和小郝吃饭，小郝买单'))!;
      expect([source.evidenceKeys, source.segments], [['card:$a'], [(0, 10)]]);
      expect([for (final r in source.input.refs) (r.surface, r.descriptor)], [('小郝', '同事')]);
      expect(source.input.occurrences.single.spans, [(1, 3), (6, 8)]);
      final empty = (await readCardPeopleContent(s, b, '一个人看书'))!;
      expect([empty.input.refs, empty.input.occurrences, empty.evidenceKeys], [isEmpty, isEmpty, ['card:$b']], reason: '没有人也算认过');
      for (final id in [a, b]) {
        final st = await state(id);
        expect([st['source'], st['card_revision'], st['observed_generation'], st['observed_utc_ms']], ['day_people', 1, 1, clock.ms]);
      }
      expect([rebuilt, settled, (await lastJob())['state']], [[a, b], [day], 'done']);
    });

    test('档案里的人：模型对上时编号换成人物 id 记成提示；泛称、公众人物等不算人', () async {
      await s.x("INSERT INTO people (id, display_name, palette_id, is_self, confirmed_utc_ms) VALUES ('px','郝师傅',1,0,1)");
      final a = await write('老郝和医生聊了一会儿', urgent: true);
      model.replies.add((ids) => {'cards': [
            {'card': 'c1', 'people': [
              {'name': '老郝', 'note': '档案里的郝师傅', 'role': 'with', 'kind': 'known', 'person': 'P1'},
              {'name': '医生', 'note': '', 'role': 'mentioned', 'kind': 'generic', 'person': ''},
            ]},
          ]});
      expect(await runner.runNext(), JobRunResult.done);
      expect(model.requests.single.single['content'] as String, contains('\nP1 郝师傅\n'));
      final source = (await readCardPeopleContent(s, a, '老郝和医生聊了一会儿'))!;
      expect([for (final r in source.input.refs) (r.surface, r.hint)], [('老郝', 'px')]);
    });

    test('只有图片、没有文字的卡不发给模型，直接记"没有人"；整批都是这样的卡时不请求模型', () async {
      final img = await putImage(s, (bytes: Uint8List.fromList([1, 2]), thumb: Uint8List(1), width: 1, height: 1, takenUtcMs: null, lat: null, lon: null));
      Future<String> blank() async {
        final id = await cards.writeCard('', images: [img], inputUtcMs: clock.ms);
        await s.x('DELETE FROM card_people_state WHERE card_id=?', [id]); // 同 write：由测试登记
        await s.tx(() => requestCardPeople(s, id, urgent: true));
        return id;
      }

      final a = await blank();
      expect(await runner.runNext(), JobRunResult.done);
      expect(model.requests, isEmpty);
      expect((await state(a))['observed_generation'], (await state(a))['generation']);
      clock.ms += 1000;
      final b = await write('和小郝吃饭', urgent: true), c = await blank();
      model.replies.add((ids) => {'cards': [{'card': 'c1', 'people': [{'name': '小郝', 'note': '', 'role': 'with', 'kind': 'new'}]}]});
      expect(await runner.runNext(), JobRunResult.done);
      expect(model.requests.single.single['content'] as String, endsWith('卡片：\n[c1] 09:00\n和小郝吃饭'));
      for (final id in [b, c]) {
        expect((await state(id))['observed_generation'], (await state(id))['generation']);
      }
      expect(rebuilt, [a, b, c]);
    });

    test('请求期间改过、重新认人、删除、暂停的卡跳过，不算失败；其余照常发布', () async {
      final ids = <String>[];
      for (var i = 0; i < 5; i++) {
        clock.ms += 1000;
        ids.add(await write('第$i张，小郝来了', urgent: true));
      }
      model.during = () async {
        model.during = null;
        await cards.editCard(ids[0], '改过了', expectedRevision: 1);
        await s.tx(() => requestCardPeople(s, ids[0]));
        await s.tx(() => requestCardPeople(s, ids[1], urgent: true)); // 同一版本重新认人：版本没变，只有代际变了
        await cards.deleteCard(ids[2]);
        await s.tx(() => requestCardPeople(s, ids[3], paused: true));
      };
      expect([await runner.runNext(), rebuilt], [JobRunResult.done, [ids[4]]]);
      for (final id in ids.take(4)) {
        expect([await observed(id), (await state(id))['failures']], [false, 0], reason: id);
      }
      expect([await runner.runNext(), rebuilt.toSet()], [JobRunResult.done, {ids[4], ids[0], ids[1]}], reason: '改过的和重新认的进下一批');
    });

    test('换了日子的卡不按旧日子发布；整批都失效时不请求模型，任务作废并通知', () async {
      final a = await write('和小郝吃饭', urgent: true);
      expect(await startDayPeople(s, day), isTrue);
      await cards.editInputTime(a, at(9) - 86400000, expectedRevision: 1);
      await s.tx(() => requestCardPeople(s, a, urgent: true));
      expect([await runner.runNext(), model.requests, settled], [JobRunResult.superseded, isEmpty, [day]]);
      expect((await jobs()).first['state'], 'cancelled');
      expect([await runner.runNext(), rebuilt, settled.last], [JobRunResult.done, [a], '2026-11-29']);
    });

    test('重建失败：整笔回滚（来源、状态、任务都不变），任务退避后重来', () async {
      final a = await write('和小郝吃饭', urgent: true);
      var broken = true;
      runner = DayPeopleRunner(s, model, proofText: cards.proofText, rebuild: (_, id) async => broken ? throw StateError('重建失败') : rebuilt.add(id));
      expect(await runner.runNext(), JobRunResult.retry);
      expect([await observed(a), await readCardPeopleContent(s, a, '和小郝吃饭'), (await lastJob())['state']], [false, null, 'retry_wait']);
      broken = false;
      clock.ms += backoffMs.first;
      expect([await runner.runNext(), rebuilt], [JobRunResult.done, [a]]);
    });
  });

  group('返修与失败', () {
    test('整份不合格：带着错误返修一次，合格就发布', () async {
      final a = await write('和小郝吃饭', urgent: true);
      model.replies.add((ids) => {'cards': '[]'});
      expect([await runner.runNext(), rebuilt, model.requests.length], [JobRunResult.done, [a], 2]);
      expect(model.requests.last.last['content'], contains('cards 必须是数组'));
      expect((await state(a))['failures'], 0);
    });

    test('返修后仍不合格：批里每张各计一次，之后各自单独成批；同一代际满 3 次不再自动认，手动重试从头计', () async {
      final a = await write('和小郝吃饭', urgent: true);
      clock.ms += 1000;
      final b = await write('小郝来了', urgent: true);
      Object bad(List<String> ids) => {'cards': 'x'};
      model.replies.addAll([bad, bad, bad, bad]); // 整批、返修，再拆开一张一张也都不合格
      expect(await runner.runNext(), JobRunResult.dead);
      expect([for (final r in model.requests) FakePeople.idsOf(r)], [['c1', 'c2'], ['c1', 'c2'], ['c1'], ['c1']]);
      expect([(await state(a))['failures'], (await state(b))['failures'], (await lastJob())['last_error_class']], [1, 1, 'schemaViolation']);

      model.replies.addAll([bad, bad, bad, bad]); // a 又失败两次
      expect([await runner.runNext(), await runner.runNext()], [JobRunResult.dead, JobRunResult.dead]);
      expect([(await state(a))['failures'], (await state(b))['failures'], FakePeople.idsOf(model.requests.last)], [3, 1, ['c1']]);
      expect([await runner.runNext(), await runner.runNext(), rebuilt], [JobRunResult.done, null, [b]], reason: 'a 封顶，b 单独一批成功');

      await s.tx(() => requestCardPeople(s, a, urgent: true));
      expect([await runner.runNext(), rebuilt, (await state(a))['failures']], [JobRunResult.done, [b, a], 0]);
    });

    test('整批回复为空或返修后仍不合格：拆开一张一张重发，拿到的照常发布，单张仍不行的只记那张', () async {
      final a = await write('和小郝吃饭', urgent: true);
      clock.ms += 1000;
      final b = await write('骂了一通', urgent: true);
      model.replies.addAll([(ids) => ProviderErrorKind.badResponse, FakePeople.ok, (ids) => ProviderErrorKind.badResponse]);
      expect(await runner.runNext(), JobRunResult.done);
      final sent = [for (final r in model.requests) r.single['content'] as String];
      expect([sent[1].contains('和小郝吃饭') && !sent[1].contains('骂了一通'), sent[2].contains('骂了一通') && !sent[2].contains('和小郝吃饭')], [true, true]);
      expect([await observed(a), await observed(b), (await state(b))['failures'], rebuilt], [true, false, 1, [a]]);

      model.replies.addAll([(ids) => ProviderErrorKind.badResponse]); // 只剩一张：不用拆，按服务出错退避
      expect(await runner.runNext(), JobRunResult.retry);
      expect(model.requests, hasLength(4));
    });

    test('缺卡：返修后仍缺的只记那张；返修反而整份不合格时用第一次的结果；返修缺得更多时也用第一次的', () async {
      final ids = <String>[];
      for (var i = 0; i < 3; i++) {
        clock.ms += 1000;
        ids.add(await write('第$i张，小郝来了', urgent: true));
      }
      Object only(List<String> keep) => FakePeople.ok(keep);
      model.replies.addAll([(x) => only(['c1']), (x) => only(['c1', 'c2'])]);
      expect([await runner.runNext(), rebuilt], [JobRunResult.done, [ids[0], ids[1]]]);
      expect([(await state(ids[2]))['failures'], (await state(ids[2]))['last_error']], [1, 'missing']);

      for (final id in ids.take(2)) {
        await s.tx(() => requestCardPeople(s, id, urgent: true));
      }
      rebuilt.clear();
      model.replies.addAll([(x) => only(['c1']), (x) => {'cards': 'x'}]);
      expect([await runner.runNext(), rebuilt, (await state(ids[1]))['failures']], [JobRunResult.done, [ids[0]], 1]);

      for (final id in ids) {
        await s.tx(() => requestCardPeople(s, id, urgent: true));
      }
      rebuilt.clear();
      model.replies.addAll([(x) => only(['c1', 'c2']), (x) => only(['c1'])]);
      expect([await runner.runNext(), rebuilt], [JobRunResult.done, [ids[0], ids[1]]]);
    });

    test('每个批次各有一次返修；同一批重试时不再返修', () async {
      final a = await write('和小郝吃饭', urgent: true);
      model.replies.addAll([(x) => {'cards': 'x'}, (x) => ProviderErrorKind.timeout]);
      expect([await runner.runNext(), (await lastJob())['repair_used']], [JobRunResult.retry, 1], reason: '返修请求发出前就记下');
      clock.ms += backoffMs.first;
      model.replies.add((x) => {'cards': 'x'});
      expect([await runner.runNext(), model.requests.length, (await state(a))['failures']], [JobRunResult.dead, 3, 1]);
      model.replies.add((x) => {'cards': 'x'});
      expect([await runner.runNext(), model.requests.length, rebuilt], [JobRunResult.done, 5, [a]], reason: '新的批次又能返修');
    });

    test('只缺卡、返修时遇到服务错误：先发布已有的', () async {
      final a = await write('和小郝吃饭', urgent: true);
      clock.ms += 1000;
      final b = await write('小郝来了', urgent: true);
      model.replies.addAll([(x) => FakePeople.ok(['c1']), (x) => ProviderErrorKind.timeout]);
      expect([await runner.runNext(), rebuilt, (await state(b))['failures'], await observed(a)], [JobRunResult.done, [a], 1, true]);
    });
  });

  group('服务、额度与租约', () {
    test('服务错误按队列退避，重试用同一批卡（期间新写的不进来）；退避用完标记服务失败，不自动再排，服务恢复后再认', () async {
      final a = await write('和小郝吃饭', urgent: true);
      model.replies.add((x) => ProviderErrorKind.timeout);
      expect(await runner.runNext(), JobRunResult.retry);
      final b = await write('后来写的，小郝也在', urgent: true);
      for (final wait in backoffMs) {
        clock.ms += wait;
        model.replies.add((x) => ProviderErrorKind.timeout);
        await runner.runNext();
      }
      expect([(await jobs()).first['state'], (await jobs()).length, settled.length], ['dead', 1, 1]);
      expect([for (final r in model.requests) FakePeople.idsOf(r)], everyElement(['c1']), reason: '固定批次');
      expect([(await state(a))['service_failed'], (await state(a))['failures'], (await state(b))['service_failed']], [1, 0, 0]);

      expect([await runner.runNext(), rebuilt, await runner.runNext()], [JobRunResult.done, [b], null], reason: '只认后来写的那张');
      await s.tx(() => clearServiceFailures(s));
      expect([await runner.runNext(), rebuilt], [JobRunResult.done, [b, a]]);
    });

    test('请求本身被拒（badRequest）：不重试，直接标记服务失败', () async {
      final a = await write('和小郝吃饭', urgent: true);
      model.replies.add((x) => ProviderErrorKind.badRequest);
      expect([await runner.runNext(), (await state(a))['service_failed'], await runner.runNext()], [JobRunResult.dead, 1, null]);
    });

    test('密钥、余额、被拦截：暂停整个识别服务并等凭据；期间不领取；不计失败，也不写成用户暂停', () async {
      for (final kind in [ProviderErrorKind.auth, ProviderErrorKind.paymentRequired, ProviderErrorKind.blockedUserAgent]) {
        final a = await write('和小郝吃饭（${kind.name}）', urgent: true);
        model.replies.add((x) => kind);
        expect(await runner.runNext(), JobRunResult.waiting, reason: kind.name);
        expect([(await lastJob())['state'], (await lastJob())['last_error_class'], await servicePaused(s)], ['waiting_dependency', kind.name, true]);
        expect([await runner.runNext(), (await state(a))['failures'], (await state(a))['paused'], (await state(a))['service_failed']], [null, 0, 0, 0]);
        await s.tx(() async {
          await clearServicePause(s);
          await wakeCredentialWaits(s, const [dayPeopleKind]);
        });
        expect(await runner.runNext(), JobRunResult.done);
      }
    });

    test('没有密钥：等凭据，不请求', () async {
      await write('和小郝吃饭', urgent: true);
      model.hasCredentials = false;
      expect([await runner.runNext(), (await lastJob())['last_error_class'], model.requests, settled], [JobRunResult.waiting, 'credentials', isEmpty, isEmpty]);
      expect(await runner.runNext(), isNull);
    });

    test('额度用完：次日零点自动领取，不算失败也不占重试次数；提前开始不会打断等额度', () async {
      final a = await write('和小郝吃饭', urgent: true);
      expect(await reserveRequest(s, dayPeopleKind, units: dayPeopleDailyRequests, limit: dayPeopleDailyRequests), isTrue);
      expect(await runner.runNext(), JobRunResult.waiting);
      final job = await lastJob();
      expect([job['state'], job['last_error_class'], job['attempt'], job['next_attempt_utc_ms'], (await state(a))['failures']],
          ['retry_wait', 'quota', 0, nextClefDay(s), 0]);
      expect([await startDayPeople(s, day), (await lastJob())['next_attempt_utc_ms'], await runner.runNext()], [true, nextClefDay(s), null]);
      expect(settled, isEmpty);
      clock.ms = nextClefDay(s);
      expect([await runner.runNext(), rebuilt], [JobRunResult.done, [a]]);
    });

    test('额度只够主请求：只缺卡时先发布已有的；整份不合格时等次日，返修机会不消耗', () async {
      final a = await write('和小郝吃饭', urgent: true);
      clock.ms += 1000;
      final b = await write('小郝来了', urgent: true);
      await reserveRequest(s, dayPeopleKind, units: dayPeopleDailyRequests - 1, limit: dayPeopleDailyRequests);
      model.replies.add((x) => FakePeople.ok(['c1']));
      expect([await runner.runNext(), rebuilt, (await state(b))['failures'], (await lastJob())['repair_used']], [JobRunResult.done, [a], 1, 0]);

      clock.ms += 86400000;
      await reserveRequest(s, dayPeopleKind, units: dayPeopleDailyRequests - 1, limit: dayPeopleDailyRequests);
      model.replies.add((x) => {'cards': 'x'});
      expect([await runner.runNext(), (await lastJob())['repair_used'], (await lastJob())['last_error_class']], [JobRunResult.waiting, 0, 'quota']);
      clock.ms = nextClefDay(s);
      model.replies.add((x) => {'cards': 'x'});
      expect([await runner.runNext(), rebuilt], [JobRunResult.done, [a, b]]);
    });

    test('退避中的任务可以提前开始', () async {
      await write('和小郝吃饭', urgent: true);
      model.replies.add((x) => ProviderErrorKind.timeout);
      expect([await runner.runNext(), await runner.runNext()], [JobRunResult.retry, null]);
      expect([await startDayPeople(s, day), await runner.runNext()], [true, JobRunResult.done]);
    });

    test('请求途中租约被接管：旧执行者什么都不写；接管者用同一批', () async {
      final a = await write('和小郝吃饭', urgent: true);
      final other = DayPeopleRunner(s, FakePeople(), proofText: cards.proofText, rebuild: (_, id) async => rebuilt.add('接管 $id'));
      JobRunResult? taken;
      model.during = () async {
        clock.ms += leaseMs + 1;
        taken = await other.runNext();
      };
      expect([await runner.runNext(), taken, rebuilt, settled], [JobRunResult.lost, JobRunResult.done, ['接管 $a'], isEmpty]);
      expect((await jobs()).length, 1);
    });
  });
}
