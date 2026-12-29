// 由用户说了算的重新整理与重试（docs/control-plan.md §4、§5）：内容没变也重做、次序、停下、没做成的马上再来、旧写法的日子、不受额度限制。
// 各个任务用真的执行者和假模型，全部虚构。
import 'package:drift/native.dart';
import 'package:test/test.dart';
import 'package:timezone/data/latest.dart' as tzdata;
import 'package:zizhuan_core/assembly/assembly.dart';
import 'package:zizhuan_core/assembly/redo.dart';
import 'package:zizhuan_core/base/src/clock.dart';
import 'package:zizhuan_core/base/src/ids.dart';
import 'package:zizhuan_core/cards/src/cards.dart';
import 'package:zizhuan_core/day/src/day_summary_context.dart';
import 'package:zizhuan_core/day/src/day_summary_runner.dart';
import 'package:zizhuan_core/infra/src/ai/envelope.dart';
import 'package:zizhuan_core/infra/src/ai/model_call.dart';
import 'package:zizhuan_core/infra/src/db/database.dart';
import 'package:zizhuan_core/infra/src/db/store.dart';
import 'package:zizhuan_core/people/src/ai/day_people_model.dart';
import 'package:zizhuan_core/people/src/people_card_collaborator.dart' show recognizeCardPeople;
import 'package:zizhuan_core/time/src/jobs/day_events_runner.dart';

import '../support/fake_task_model.dart';

const tz = 'Asia/Shanghai';

class FakePeople implements DayPeopleModel {
  FakePeople(this.log);
  final List<String> log;
  ProviderErrorKind? error;
  @override
  bool hasCredentials = true;
  @override
  Future<ModelReply> request(List<Map<String, Object?>> messages, {required Future<void> Function() beforeRequest}) async {
    await beforeRequest();
    log.add('people');
    if (error != null) return (error: error, raw: null);
    final ids = [for (final m in RegExp(r'^\[(c\d+)\]', multiLine: true).allMatches(messages.first['content'] as String)) m[1]!];
    return (error: null, raw: {'cards': [for (final id in ids) {'card': id, 'people': [{'name': '小郝', 'note': '', 'role': 'with', 'kind': 'known', 'person': 'P1'}]}]});
  }
}

class FakeSummarizer implements DaySummarizer {
  FakeSummarizer(this.log);
  final List<String> log;
  @override
  bool hasCredentials = true;
  @override
  Future<DaySummaryOutcome> summarize(DayInput input, {required Future<void> Function() beforeRequest}) async {
    await beforeRequest();
    log.add('day');
    return DaySummaryOutcome(items: {'v': 1, 'cards': {for (final c in input.cards) c.key: {'id': c.id, 'rev': c.revision}}}, model: 'fake');
  }
}

/// 记下请求次序的假模型：一直返回同一份回复。
class Logged extends FakeTaskModel {
  Logged(this.name, this.log, Object? raw) {
    always = (error: null, raw: raw);
  }
  final String name;
  final List<String> log;
  ProviderErrorKind? error;
  @override
  Future<ModelReply> request(List<Map<String, Object?>> messages, {required Future<void> Function() beforeRequest}) async {
    final r = await super.request(messages, beforeRequest: beforeRequest);
    log.add(name);
    return error == null ? r : (error: error, raw: null);
  }
}

void main() {
  setUpAll(tzdata.initializeTimeZones);
  late AppDb db;
  late Store s;
  late FakeClock clock;
  late CardCommands cards;
  late List<String> log;
  late FakePeople people;
  late FakeSummarizer summarizer;
  late Logged pronouns, notes, stories, portraits, self;

  setUp(() async {
    db = assembledDb(NativeDatabase.memory());
    clock = FakeClock(DateTime.utc(2026, 11, 28, 4).millisecondsSinceEpoch);
    s = assembledStore(db, clock, newId: sequentialIds('x'));
    cards = cardCommands(s);
    log = [];
    people = FakePeople(log);
    summarizer = FakeSummarizer(log);
    pronouns = Logged('pronouns', log, {'who': [{'n': 1, 'ref': '小郝'}], 'talk': <Object?>[], 'profile': <Object?>[]});
    notes = Logged('notes', log, {'events': [for (final x in ['打球', '请客', '赢了']) {'card': 'c1', 'kind': 'happen', 'who': ['小郝'], 'to': ['我'], 'what': '小郝$x', 'known': '亲历', 'weight': 3, 'quote': '小郝'}]});
    stories = Logged('stories', log, const {});
    portraits = Logged('portrait', log, const {})..error = ProviderErrorKind.unavailable;
    self = Logged('self', log, const {})..error = ProviderErrorKind.unavailable;
    await s.x("INSERT INTO people (id, display_name, palette_id, is_self, confirmed_utc_ms) VALUES ('hao','小郝',1,0,1)");
    await s.x("INSERT INTO settings (name, value_json) VALUES ('portrait_batch_last_utc_ms', '${clock.ms}')");
  });
  tearDown(() => db.close());

  /// 像 App 里那样一轮轮做，直到没有可做的。
  Future<void> work() async {
    for (var i = 0; i < 200; i++) {
      final did = [
        await pumpRedo(s, tzName: tz) ? 1 : null,
        await dayPeopleRunner(s, people).runNext(),
        await DaySummaryRunner(s, summarizer).runNext(),
        await DayEventsRunner(s, null).runNext(),
        await dayPronounsRunner(s, pronouns).runNext(),
        await dayNotesRunner(s, notes).runNext(),
        await pairStoryRunner(s, stories).runNext(),
        await personPortraitRunner(s, portraits, selfModel: self, tzName: tz).runNext(),
      ];
      if (did.every((x) => x == null)) return;
    }
    fail('一直没有做完：$log');
  }

  Future<String> card(String text, int day) => cards.writeCard(text, inputUtcMs: DateTime.utc(2026, 11, day, 2).millisecondsSinceEpoch);
  Future<String> done(String table, String date) async => (await s.q('SELECT done_hash FROM $table WHERE logical_date=?', [date])).single['done_hash'] as String;

  /// 写两天、按原来的规则做完一遍。
  Future<void> twoDays() async {
    await card('和小郝打球，他赢了。', 26);
    await card('小郝请客，他买的单。', 27);
    clock.ms += 3 * 3600000;
    await work();
    expect(log.toSet(), {'people', 'day', 'pronouns', 'notes'});
    log.clear();
    await work();
    expect(log, isEmpty, reason: '内容没变，不再做');
  }

  test('内容没变也重做：先认人，再别的，最后写画像；做完进度齐了，不满意可以再来一遍', () async {
    await twoDays();
    clock.ms += 1000;
    expect(await requestRedo(s, ['2026-11-27', '2026-11-20'], RedoPart.values.toSet(), tzName: tz), 1, reason: '没有卡片的日子不算');
    expect((await redoProgress(s))!.active, isTrue);
    await work();
    expect(log.first, 'people');
    expect(log.where((x) => x == 'people').length, 1, reason: '只有那一天');
    expect(log, containsAll(['day', 'pronouns', 'notes', 'portrait']));
    expect(log.indexOf('portrait'), greaterThan(log.lastIndexOf('notes')));
    final p = (await redoProgress(s))!;
    expect([p.days, p.daysDone, p.failed.length, p.portraitsLeft], [1, 1, 0, 1], reason: '画像还在等着再试');

    clock.ms += 1000;
    log.clear();
    await requestRedo(s, ['2026-11-27'], {RedoPart.notes}, tzName: tz);
    await work();
    expect(log, ['pronouns', 'notes'], reason: '只重做选的部分（记账带着"他 / 她"）；上一批换成这一批');
    expect((await redoProgress(s))!.active, isFalse);
    await dismissRedo(s);
    expect(await redoProgress(s), isNull);
  });

  test('停下：没开始的不做了，指纹、认出来的人都照旧，之后也不会自己再重做', () async {
    await twoDays();
    final hash = await done('relation_days', '2026-11-27');
    await requestRedo(s, ['2026-11-26', '2026-11-27'], {RedoPart.people, RedoPart.day, RedoPart.notes}, tzName: tz);
    await stopRedo(s);
    await work();
    expect(log, isEmpty);
    expect(await redoProgress(s), isNull);
    expect((await s.q('SELECT COUNT(*) AS n FROM card_people_state WHERE observed_generation=generation')).single['n'], 2);

    await requestRedo(s, ['2026-11-27'], {RedoPart.notes}, tzName: tz);
    await pumpRedo(s, tzName: tz);
    await stopRedo(s);
    expect(await done('relation_days', '2026-11-27'), hash);
    await work();
    expect(log, isEmpty);
  });

  test('没做成不用等：退避中的马上再来，放弃了的重新排；重新整理里没成的也接着做完', () async {
    await twoDays();
    clock.ms += 1000;
    notes.error = ProviderErrorKind.unavailable;
    await requestRedo(s, ['2026-11-26', '2026-11-27'], {RedoPart.notes}, tzName: tz);
    await work();
    expect(log, ['pronouns', 'pronouns', 'notes', 'notes']);
    var failed = await failedWork(s);
    expect([for (final f in failed) (f.kind, f.error, f.nextUtcMs != null)], [('day_relations', 'unavailable', true), ('day_relations', 'unavailable', true)]);
    await s.x("UPDATE processing_jobs SET attempt=5 WHERE state='retry_wait' AND subject_id='2026-11-26'");
    expect(await retryFailedNow(s, tzName: tz), 2);
    await work();
    expect(log.length, 6, reason: '两天都马上又试了一次');
    failed = await failedWork(s);
    expect([for (final f in failed) if (f.nextUtcMs == null) f.subject], ['2026-11-26'], reason: '第六次失败：放弃');
    expect((await redoProgress(s))!.failed.single, (date: '2026-11-26', part: 'notes', error: 'unavailable'));
    notes.error = null;
    await retryFailedNow(s, tzName: tz);
    await work();
    expect(await failedWork(s), isEmpty);
    final p = (await redoProgress(s))!;
    expect([p.daysDone, p.failed.length, p.active], [2, 0, false]);
  });

  test('一张卡认了几次都没认成：算没做成，现在重试就再认；画像放弃了也能重新排', () async {
    final id = await card('和小郝打球。', 27);
    await s.x('UPDATE card_people_state SET failed_generation=generation, failures=3, last_error=? WHERE card_id=?', ['schemaViolation', id]);
    expect((await failedWork(s)).single, (kind: 'card', subject: id, error: 'schemaViolation', nextUtcMs: null));
    await retryFailedNow(s, tzName: tz);
    await work();
    expect(log, contains('people'));
    expect((await failedWork(s)).where((f) => f.kind == 'card'), isEmpty);
    await requestRedo(s, ['2026-11-27'], {RedoPart.portraits}, tzName: tz);
    await s.x("UPDATE processing_jobs SET state='dead', last_error_class='timeout', finished_utc_ms=? WHERE kind='person_portrait'", [clock.ms]);
    log.clear();
    await retryFailedNow(s, tzName: tz);
    await work();
    expect(log, contains('portrait'));
  });

  test('旧写法的日子：换了提示词以前做的；用户要求的不受每天的请求额度限制', () async {
    await notePromptVersions(s);
    await twoDays();
    await notePromptVersions(s);
    expect(await outdatedDays(s), isEmpty);
    await s.x("UPDATE relation_days SET prompt_version='day_notes_v0' WHERE logical_date='2026-11-26'");
    expect(await outdatedDays(s), {'2026-11-26'});
    clock.ms += 1000;
    await s.x("UPDATE settings SET value_json='{\"people\":[\"old\",0],\"day\":[\"old\",0]}' WHERE name='prompts_since'");
    await notePromptVersions(s);
    expect(await outdatedDays(s), {'2026-11-26', '2026-11-27'});

    await s.x("UPDATE settings SET value_json='100000' WHERE name LIKE 'day_people_requests:%'");
    final id = (await s.q("SELECT id FROM cards WHERE record_date='2026-11-26'")).single['id'] as String;
    await recognizeCardPeople(s, id);
    await work();
    expect(log, isNot(contains('people')), reason: '额度用完，等明天');
    await requestRedo(s, ['2026-11-26'], {RedoPart.people}, tzName: tz);
    await work();
    expect(log, contains('people'));
  });

  test('0.12.1、0.13 升级：重读写过"他 / 她"的日子、一条塞了几件不同时候的重事的日子，画像都重写；只做一次；从更早的版本来的不另外重读', () async {
    await card('和小郝打球，他赢了。', 26);
    await card('小郝请客。', 27);
    await card('歇了一天。', 25);
    clock.ms += 3 * 3600000;
    await work();
    Future<List<Object?>> asked() async => [for (final r in await s.q("SELECT DISTINCT logical_date FROM redo_days WHERE part='notes' ORDER BY logical_date")) r['logical_date']];
    await fixUnderstanding(s, tzName: tz);
    expect(await asked(), ['2026-11-26']);
    expect((await s.q("SELECT DISTINCT logical_date FROM redo_days WHERE part='portraits'")).length, 3);
    await stopRedo(s);
    await s.x('DELETE FROM redo_days');
    await fixUnderstanding(s, tzName: tz);
    expect(await asked(), isEmpty, reason: '只做一次');
    // 已经按 0.12.1 读过的：只重读"他们"只写了一个人的那天
    await s.x("UPDATE settings SET value_json='1' WHERE name='understand_fix'");
    await fixUnderstanding(s, tzName: tz);
    expect([await asked(), (await s.q("SELECT 1 FROM redo_days WHERE part='portraits'")).length], [isEmpty, 0], reason: '都认得好好的，不重读');
    await card('他们俩都来了。', 24);
    clock.ms += 3 * 3600000;
    await work();
    await stopRedo(s);
    await s.x('DELETE FROM redo_days');
    await s.x("UPDATE settings SET value_json='1' WHERE name='understand_fix'");
    await fixUnderstanding(s, tzName: tz);
    expect(await asked(), ['2026-11-24']);
    await stopRedo(s);
    await s.x('DELETE FROM redo_days');
    await s.x("DELETE FROM settings WHERE name='understand_fix'");
    await s.x("UPDATE notes SET weight=4, detail_json=json_set(detail_json, '\$.when', '今天；暑假；上周六') WHERE rowid=(SELECT MIN(rowid) FROM notes WHERE logical_date='2026-11-27' AND about='event')");
    await fixUnderstanding(s, tzName: tz);
    expect(await asked(), ['2026-11-24', '2026-11-26', '2026-11-27']);
    await stopRedo(s);
    await s.x('DELETE FROM redo_days');
    await s.x("DELETE FROM settings WHERE name IN ('understand_fix','understand_once')");
    await upgradeUnderstanding(s, tzName: tz);
    await fixUnderstanding(s, tzName: tz);
    expect((await asked()).length, 4, reason: '全读一遍时已经按新的读了');
  });
}
