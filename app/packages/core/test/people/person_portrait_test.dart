// AI 人物画像（2026-12-14）：输入带 TA 的卡片（同卡的人）、关系网里的边与指标、用户自己的认识、用户划掉的结论，别人的卡不进来；
// 指纹不随日子过去变；校验把卡片编号换成 id、按张数与跨度算把握度；执行者等关系抽取做完；自动任务指纹没变不调模型，"现在分析"照样重做；
// 每晚 23 点的批次，错过了下次打开补做，只排内容变了的人。
import 'dart:convert';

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
import 'package:zizhuan_core/people/src/network/person_network.dart';
import 'package:zizhuan_core/people/src/network/notes_runner.dart';
import 'package:zizhuan_core/people/src/portrait/portrait_check.dart';
import 'package:zizhuan_core/people/src/pronouns/pronoun_runner.dart';
import 'package:zizhuan_core/people/src/portrait/portrait_input.dart';
import 'package:zizhuan_core/people/src/portrait/portrait_jobs.dart';
import 'package:zizhuan_core/people/src/portrait/portrait_runner.dart';

import '../support/fake_task_model.dart';
import '../support/people_source.dart' show markObserved;

const tz = 'Asia/Shanghai';

ModelReply portrait({List<Map<String, Object?>>? findings, List<Map<String, Object?>>? tags}) => (
      error: null,
      raw: {
        'summary': '小张是你的老同学。',
        'tags': tags ?? [{'text': '老同学', 'layer': 'L1_fact', 'cards': ['c01']}],
        'findings': findings ?? [{'layer': 'L1_fact', 'dimension': 'role', 'statement': '大学同学', 'framework': 'role', 'cards': ['c01']}],
        'network': '在大学圈里。',
        'gaps': ['不清楚工作'],
        'questions': ['TA 现在做什么工作？'],
      },
    );

void main() {
  setUpAll(tzdata.initializeTimeZones);
  late AppDb db;
  late Store s;
  late FakeClock clock;
  late CardCommands cards;
  late FakeTaskModel fake, relFake;
  late PersonPortraitRunner runner;
  late DayNotesRunner notes;
  late DayPronounsRunner pronouns;
  var n = 0;

  setUp(() async {
    db = assembledDb(NativeDatabase.memory());
    clock = FakeClock(DateTime.utc(2026, 11, 28, 1).millisecondsSinceEpoch); // 上海 09:00
    s = assembledStore(db, clock, newId: sequentialIds('r'));
    cards = cardCommands(s);
    fake = FakeTaskModel('fable');
    relFake = FakeTaskModel()..always = (error: null, raw: {'between': [], 'me': []});
    runner = PersonPortraitRunner(s, fake, tzName: tz);
    notes = DayNotesRunner(s, relFake);
    pronouns = dayPronounsRunner(s, FakeTaskModel()..always = (error: null, raw: {'cards': []})); // 画像先等"他 / 她"和关系（docs/person-views-plan.md §3）
    await s.x("INSERT INTO people (id, display_name, palette_id, is_self, confirmed_utc_ms) VALUES ('me','我',0,1,1), ('pa','小张',1,0,1), "
        "('pb','老王',2,0,1), ('pc','妈妈',3,0,1)");
    n = 0;
  });
  tearDown(() => db.close());

  Future<String> card(String text, Map<String, String> people, {int? at}) async {
    final c = await cards.writeCard(text, autoAnalyze: false, inputUtcMs: at);
    await markObserved(s, c);
    for (final MapEntry(:key, :value) in people.entries) {
      await s.x("INSERT INTO card_people (id,card_id,card_revision,observation_id,segment,person_id,role,surface,source) VALUES (?,?,1,'obs',0,?,?,?,'ai')",
          ['m${++n}', c, key, value, key]);
    }
    return c;
  }

  Future<PortraitInput?> input(String person) async => readPortraitInput(s, person, await readNetwork(s, today: portraitToday(s, tz)));
  Future<void> drainNotes() async {
    while (await pronouns.runNext() != null || await notes.runNext() != null) {}
  }

  const p = 'participant', m = 'mentioned';

  test('正文里不出现依据编号：括号里的去掉，写进句子的换成"那条记录"；别的字母数字不动', () {
    expect({
      for (final t in const ['他遇事先扛着（c01、c02）。', '他很细心（见 C03，c05 等），话不多', 'c04 提到他买单', '在 c03 和 c05 里都提过钱', '你说过他"靠得住"（u1）', 'C919 首飞那天他在 B12 楼，用 USB3 拷了 c1 文件'])
        t: withoutCodes(t),
    }.values, ['他遇事先扛着。', '他很细心，话不多', '那条记录提到他买单', '在那几条记录里都提过钱', '你说过他"靠得住"', 'C919 首飞那天他在 B12 楼，用 USB3 拷了 c1 文件']);
  });

  test('输入：TA 的卡片与同卡的人、关系网的边与指标、用户自己的认识、划掉的结论；别人的卡不进来；指纹不随日子变、随认识变', () async {
    final c1 = await card('和小张、老王吃饭。', {'pa': p, 'pb': p, 'me': p}, at: DateTime.utc(2026, 11, 20, 4).millisecondsSinceEpoch);
    await card('小张帮我搬家。', {'pa': p});
    await card('老王一个人去钓鱼。', {'pb': p});
    await s.x("INSERT INTO notes (id,logical_date,card_id,about,a_person_id,b_person_id,text,quote,created_utc_ms) "
        "VALUES ('e1','2026-11-20',?,'pair','pa','pb','老王请客','和小张、老王吃饭',1)", [c1]);
    await s.x("INSERT INTO pair_stories (pair_key,a_person_id,b_person_id,label,how,now,tone,story,note_ids_json,source_hash,generated_utc_ms,model,prompt_version) "
        "VALUES ('pa|pb','pa','pb','老请客','event','轮流请','good','老王常请小张吃饭','[\"e1\"]','h',1,'m','v')");
    await peopleCommands(s).setPairLabel('pa', 'pb', '饭友');
    await s.x("INSERT INTO person_groups (id,name,position,created_utc_ms,bond) VALUES ('g2','球队',1,1,'球友')");
    await s.x("INSERT INTO person_group_members (id,group_id,person_id,position,created_utc_ms) VALUES ('gm2','g2','pa',0,1), ('gm3','g2','pb',1,1)");
    await s.x("INSERT INTO user_relations (relation_key,a_person_id,b_person_id,kind,directed,period,state,created_utc_ms) "
        "VALUES ('u1','me','pa','classmate',0,'current','active',1)");
    await s.x("INSERT INTO person_aliases (id,person_id,alias,alias_norm,scope,source,created_utc_ms) VALUES ('a1','pa','张哥','张哥','global','user',1)");
    await s.x("INSERT INTO person_fields (id,person_id,label,value,position,created_utc_ms) VALUES ('f1','pa','生日','3月5日',0,1)");
    await s.x("INSERT INTO person_groups (id,name,position,created_utc_ms) VALUES ('g1','大学',0,1)");
    await s.x("INSERT INTO person_group_members (id,group_id,person_id,position,created_utc_ms) VALUES ('gm1','g1','pa',0,1)");
    await s.x("INSERT INTO person_tags (id,person_id,tag,created_utc_ms) VALUES ('t1','pa','靠谱',1)");
    await s.x("INSERT INTO person_notes (id,person_id,text,created_utc_ms,input_utc_ms,input_tz) VALUES ('n1','pa','大学室友',1,?,'Asia/Shanghai'), "
        "('n0','pa','话不多',1,NULL,NULL)", [DateTime.utc(2026, 11, 21, 4).millisecondsSinceEpoch]);
    await s.x("INSERT INTO portrait_revocations (id,person_id,text,created_utc_ms) VALUES ('rv','pa','迁就型',1)");
    final x = (await input('pa'))!;
    expect(x.message, startsWith('分析对象：小张\n你写过的、和 小张 有关的卡片（2 张，按时间）：\n'
        '[c01] 2026-11-20 12:00（小张：在场；同卡还有：老王）\n和小张、老王吃饭。\n[c02] 2026-11-28 09:00（小张：在场）\n小张帮我搬家。\n'));
    for (final line in [
      '- 与 老王：你标的：饭友；日记里看出来的：老请客，现在轮流请（见 c01）：老王常请小张吃饭；同在圈子「球队」（球友）；同卡 1 次（两人都在场 1 次）',
      '- 关系网里直接关联 1 人',
      '- 也叫：张哥',
      '- 你和 TA 的关系：同学',
      '- 资料：生日：3月5日',
      '- 分组：大学、球队',
      '- 你的标签：靠谱',
      '- 你的看法（按写下的时间，较新的为准）：\n  - 1970-01-01 08:00：话不多\n  - 2026-11-21 12:00：大学室友',
      '用户说不对的（不要再写，也不要换个说法再写）：\n- 迁就型',
    ]) {
      expect(x.message, contains(line));
    }
    expect(x.message, isNot(contains('钓鱼')));
    expect(x.message.indexOf('网络指标'), lessThan(x.message.indexOf('用户自己的认识')));
    expect(x.cardIds['c01'], c1);
    clock.advance(const Duration(days: 3));
    expect((await input('pa'))!.hash, x.hash); // 关系强度衰减了，但指纹不变
    await s.x("INSERT INTO person_tags (id,person_id,tag,created_utc_ms) VALUES ('t2','pa','爱运动',2)");
    expect((await input('pa'))!.hash, isNot(x.hash));
    expect(await input('pc'), isNull); // 没有卡片
    expect(await input('me'), isNull);
  });

  group('校验', () {
    final x = PortraitInput(personId: 'pa', name: '小张', hash: 'h', message: '',
        cardIds: {'c01': 'A', 'c02': 'B', 'c03': 'C', 'c04': 'D'},
        cardDates: {'c01': '2026-01-01', 'c02': '2026-01-02', 'c03': '2026-03-01', 'c04': '2026-03-02'});
    Map<String, Object?> f(List<String> cards, {String dimension = 'role', String layer = 'L1_fact'}) =>
        {'layer': layer, 'dimension': dimension, 'statement': '判断', 'framework': 'none', 'cards': cards};

    test('编号换成卡片 id；不合格的丢掉；把握度按张数与跨度本地算；情绪稳定最多"中"', () {
      final r = checkPortrait(portrait(findings: [
        f(['c01']),
        f(['c01', 'c02', 'c09']),
        f(['c01', 'c02', 'c03']),
        f(['c01', 'c02', 'c03', 'c04'], dimension: 'emotional_stability', layer: 'L3_trait'),
        f(['c09']),
        f(['c01'], dimension: 'zodiac'),
      ], tags: [
        {'text': '老同学', 'layer': 'L1_fact', 'cards': ['c01']},
        {'text': '老同学', 'layer': 'L2_relation', 'cards': ['c02']},
        {'text': '没有依据', 'layer': 'L1_fact', 'cards': []},
      ]).raw, x);
      expect(r.structural, isEmpty);
      final p = r.portrait!;
      expect([for (final f in p['findings'] as List) '${(f as Map)['cards']}:${f['confidence']}'],
          ['[A]:low', '[A, B]:medium', '[A, B, C]:high', '[A, B, C, D]:medium']);
      expect([for (final t in p['tags'] as List) (t as Map)['text']], ['老同学']);
      expect(r.dropped, hasLength(3));
      expect(p['gaps'], ['不清楚工作']);
    });

    test('缺字段或没有一条合法分析：要返修', () {
      expect(checkPortrait({'summary': 'x'}, x).structural, isNotEmpty);
      expect(checkPortrait(portrait(findings: [f(['c09'])]).raw, x).structural.single, contains('合法的依据编号'));
    });
  });

  test('"现在分析"：先等关系抽取做完；写入画像（编号换成 id）；内容没变也重做；自动任务指纹没变不调模型', () async {
    final c1 = await card('和小张、老王吃饭。', {'pa': p, 'pb': p});
    expect(await requestPortrait(s, 'pa', tzName: tz), isTrue);
    expect(await runner.runNext(), isNull); // 关系抽取还有任务
    await drainNotes();
    fake.replies.add(portrait());
    expect(await runner.runNext(), JobRunResult.done);
    expect(fake.calls.single.single['content'], startsWith('分析对象：小张'));
    final row = (await s.q('SELECT * FROM person_portraits WHERE person_id=?', ['pa'])).single;
    expect(row['model'], 'fable');
    expect(jsonDecode(row['card_ids_json'] as String), [c1]);
    final saved = jsonDecode(row['portrait_json'] as String) as Map;
    expect(saved['findings'], [{'layer': 'L1_fact', 'dimension': 'role', 'framework': 'role', 'statement': '大学同学', 'cards': [c1], 'confidence': 'low'}]);
    expect(saved['summary'], '小张是你的老同学。');

    expect(await requestPortrait(s, 'pa', tzName: tz), isTrue);
    fake.replies.add(portrait());
    expect(await runner.runNext(), JobRunResult.done);
    expect(fake.calls, hasLength(2));

    await s.tx(() => personPortraitQueue(s).enqueue('pa', idempotencyKey: '$personPortraitKind:pa', stage: portraitAuto));
    expect(await runner.runNext(), JobRunResult.done);
    expect(fake.calls, hasLength(2));
  });

  test('人归档或合并了：任务取消', () async {
    await card('小张来了。', {'pa': p});
    await requestPortrait(s, 'pa', tzName: tz);
    await drainNotes(); // 有字的日子都要读一遍，画像先等它
    await s.x("UPDATE people SET archived_utc_ms=1 WHERE id='pa'");
    expect(await runner.runNext(), JobRunResult.superseded);
    expect(fake.calls, isEmpty);
  });

  test('结构不对返修一次；仍不对按失败退避', () async {
    await card('小张来了。', {'pa': p});
    await requestPortrait(s, 'pa', tzName: tz);
    await drainNotes();
    fake.replies.addAll([(error: null, raw: {'summary': 'x'}), (error: null, raw: {'summary': 'x'})]);
    expect(await runner.runNext(), JobRunResult.retry);
    expect(fake.calls, hasLength(2));
    expect(fake.calls.last.last['content'], contains('缺少 tags'));
  });

  group('每晚 23 点的批次', () {
    test('到点判断：上次批次早于最近一个 23 点就做；从没做过也做', () {
      int sh(int d, int h) => DateTime.utc(2026, 11, d, h - 8).millisecondsSinceEpoch; // 上海墙上时间
      expect(portraitBatchDue(null, sh(28, 9), tz), isTrue);
      expect(portraitBatchDue(sh(27, 23) + 60000, sh(28, 22), tz), isFalse);
      expect(portraitBatchDue(sh(27, 23) + 60000, sh(28, 23) + 1, tz), isTrue);
      expect(portraitBatchDue(sh(27, 22), sh(28, 9), tz), isTrue); // 昨晚 23 点没开着，今早打开补做
    });

    test('只排有卡片、内容变了的人；同一晚不重复；第二天加了卡只重做那个人', () async {
      await card('和小张、老王吃饭。', {'pa': p, 'pb': m});
      fake.always = portrait();
      expect(await runPortraitBatchIfDue(s, tzName: tz), 2); // 妈妈没有卡片
      await drainNotes();
      while (await runner.runNext() != null) {}
      expect(fake.calls, hasLength(2));
      expect(await runPortraitBatchIfDue(s, tzName: tz), isNull);
      clock.advance(const Duration(hours: 14, minutes: 30)); // 当晚 23:30
      expect(await runPortraitBatchIfDue(s, tzName: tz), 0);
      await card('小张请我喝咖啡。', {'pa': p});
      clock.advance(const Duration(days: 1));
      expect(await runPortraitBatchIfDue(s, tzName: tz), 1);
      await drainNotes();
      while (await runner.runNext() != null) {}
      expect(fake.calls, hasLength(3));
      expect(fake.calls.last.single['content'], contains('小张请我喝咖啡'));
    });

    test('"全部分析"：所有有卡片的人都重做', () async {
      await card('和小张、老王吃饭。', {'pa': p, 'pb': p});
      fake.always = portrait();
      expect(await requestAllPortraits(s, tzName: tz), 2);
      await drainNotes();
      while (await runner.runNext() != null) {}
      expect(await requestAllPortraits(s, tzName: tz), 2);
    });
  });
}
