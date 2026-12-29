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
import 'package:zizhuan_core/infra/src/ai/envelope.dart' show ProviderErrorKind;
import 'package:zizhuan_core/infra/src/ai/model_call.dart';
import 'package:zizhuan_core/infra/src/db/database.dart';
import 'package:zizhuan_core/infra/src/db/store.dart';
import 'package:zizhuan_core/infra/src/jobs/job_queue.dart';
import 'package:zizhuan_core/people/src/network/ledger.dart';
import 'package:zizhuan_core/people/src/network/person_network.dart';
import 'package:zizhuan_core/people/src/network/notes_runner.dart';
import 'package:zizhuan_core/people/src/portrait/portrait_check.dart';
import 'package:zizhuan_core/people/src/ai/person_network_assets.dart' show personPortraitPromptVersion, personPortraitSchema;
import 'package:zizhuan_core/people/src/pronouns/pronoun_jobs.dart' show catchUpPronounDays;
import 'package:zizhuan_core/people/src/pronouns/pronoun_runner.dart';
import 'package:zizhuan_core/people/src/portrait/portrait_input.dart';
import 'package:zizhuan_core/people/src/portrait/portrait_jobs.dart';
import 'package:zizhuan_core/people/src/portrait/portrait_proof.dart';
import 'package:zizhuan_core/people/src/portrait/portrait_read.dart';
import 'package:zizhuan_core/people/src/portrait/portrait_runner.dart';

import '../support/fake_task_model.dart';
import '../support/people_source.dart' show markObserved;

const tz = 'Asia/Shanghai';

Map<String, Object?> part(String text, List<String> from, {String? title, String? who}) => {'title': ?title, 'who': ?who, 'text': text, 'from': from};

ModelReply portrait({List<Map<String, Object?>>? person, String first = '他拎着两袋橘子站在楼下。', List<Map<String, Object?>> heavy = const [], List<Map<String, Object?>> faces = const [], Map<String, Object?>? us,
        Object? his, List<String> changed = const []}) => (
      error: null,
      raw: {
        'thinking': '',
        'words': ['说来就来', '这个词实在是太长了不要'],
        'first': {'text': first, 'from': ['f01']},
        'heavy': heavy,
        'person': person ?? [part('你一开口，他就来了（f01）。', ['f01'], title: '叫一声就到')],
        'faces': faces,
        'us': us ?? {'path': [], 'text': '', 'from': []},
        'eyes': {'yours': part('你觉得他靠得住。', ['f01']), 'others': part('', []), 'facts': part('', []), 'why': part('', [])},
        'his_side': his ?? part('', []),
        'unseen': ['他现在做什么'],
        'changed': changed,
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
    relFake = FakeTaskModel()..always = (error: null, raw: {'events': []});
    runner = PersonPortraitRunner(s, fake, tzName: tz);
    notes = DayNotesRunner(s, relFake);
    pronouns = dayPronounsRunner(s, FakeTaskModel()..always = (error: null, raw: {'who': []})); // 画像先等"他 / 她"和关系（docs/person-views-plan.md §3）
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

  const p = 'participant';
  Future<void> drainNotes() async {
    while (await pronouns.runNext() != null || await notes.runNext() != null) {}
  }

  /// 账上的一件事（记账做完以后放进去，免得被重读换掉）。[who]、[to]：人物 id 或 me。
  Future<void> event(String card, String text, List<String> who, {List<String> to = const ['me'], int weight = 2, String date = '2026-11-28', String kind = 'happen', String known = '亲历', String guess = '', List<Object?> feel = const []}) =>
      s.x("INSERT INTO notes (id,logical_date,card_id,about,kind,text,quote,with_json,weight,detail_json,created_utc_ms) VALUES (?,?,?,'event',?,?,?,?,?,?,1)", [
        'e${++n}', date, card, kind, text, text, jsonEncode([for (final x in [...who, ...to]) if (x != 'me') x]), weight,
        jsonEncode({'who': who, 'to': to, 'known': known, if (guess.isNotEmpty) 'guess': guess, if (feel.isNotEmpty) 'feel': feel}),
      ]);

  /// 小张：三件事，够写短版。
  Future<List<String>> three() async {
    final out = [for (var i = 1; i <= 3; i++) await card('小张帮我搬第 $i 次家。', {'pa': p})];
    await catchUpPronounDays(s); // 先都做完：再读一遍会把下面放进去的换掉
    await drainNotes();
    for (final (i, c) in out.indexed) {
      await event(c, '小张帮你搬第 ${i + 1} 次家', ['pa'], weight: 3);
    }
    return out;
  }

  Future<PortraitInput?> input(String person) async => readPortraitInput(s, person, await readNetwork(s, today: portraitToday(s, tz)));

  test('正文里不出现依据编号：括号里的去掉，写进句子的换成"那条记录"；别的字母数字不动', () {
    expect({
      for (final t in const ['他遇事先扛着（c01、c02）。', '他很细心（见 C03，c05 等），话不多', 'c04 提到他买单', '在 c03 和 c05 里都提过钱', '你说过他"靠得住"（u1）', 'C919 首飞那天他在 B12 楼，用 USB3 拷了 c1 文件'])
        t: withoutCodes(t),
    }.values, ['他遇事先扛着。', '他很细心，话不多', '那条记录提到他买单', '在那几条记录里都提过钱', '你说过他"靠得住"', 'C919 首飞那天他在 B12 楼，用 USB3 拷了 c1 文件']);
  });

  test('最重的事按账上的分量排，一样重的照原来的次序', () {
    expect(heaviestFirst([('眼睛', [4]), ('域名', [3, 3]), ('那件事', [2, 5]), ('开题', [4, 1])]), ['那件事', '眼睛', '开题', '域名']);
  });

  test('最重的事写含糊了：开头没说是什么事、几天的事写成同一天，都列出来；猜的只留真在猜的', () {
    expect(muddles('暑假那次', '这些事你一直没放下。', const ['2026-11-20']).single, contains('第一句先写清'));
    expect(muddles('店门口', '你们在店门口被赶。同一天你又做了那个梦。', const ['2026-11-20', '2026-12-27']).single, contains('2026-11-20、2026-12-27'));
    expect(muddles('店门口', '你们在店门口被赶，当天晚上她还在气。', const ['2026-11-20', '2026-11-20']), isEmpty);
    expect([realGuess('怎么想的没写。'), realGuess('你猜他是故意的，他没说过。')], ['', '你猜他是故意的，他没说过。']);
  });

  test('只被提到的事：不标 ★，写长写短也不算它；一小句从 TA 开头的算在里面', () async {
    final c = [for (var i = 0; i < 4; i++) await card('小张、老王。', {'pa': p, 'pb': p})];
    await catchUpPronounDays(s);
    await drainNotes();
    Future<void> put(String card, String text, List<String> who) => s.x("INSERT INTO notes (id,logical_date,card_id,about,kind,text,quote,with_json,weight,detail_json,created_utc_ms) VALUES (?,'2026-11-28',?,'event','happen',?,?,'[\"pa\"]',4,?,1)",
        ['e${++n}', card, text, text, jsonEncode({'who': who, 'to': <String>[], 'known': '亲历'})]);
    await put(c[0], '老王去参加小张的婚礼', ['pb']);
    await put(c[1], '你和老王提过想拉小张一起拼车', ['me', 'pb']);
    await put(c[2], '小张答应了，你很高兴', ['me']);
    var x = (await input('pa'))!;
    expect([x.level, for (final e in x.events.values) e.text], [PortraitLevel.card, '小张答应了，你很高兴']);
    await put(c[3], '小张帮你搬家', ['pa']);
    await put(c[3], '小张请你吃饭', ['pa']);
    x = (await input('pa'))!;
    expect([x.level, x.events.length], [PortraitLevel.short, 5]);
    expect(x.message, allOf(contains('2026-11-28 只提到小张 亲历'), contains('分量4★ 亲历')));
  });

  test('漏出来的"账上没有……"半句去掉，标点理顺；"账上没钱"这样的正经话不动', () {
    expect([
      for (final t in const ['你猜他是故意的，这个只是你的估计，账上没有他说过。', '面试邀请来了，你先列会被追问的地方，。', '材料里没写他怎么想。', '店里账上没钱，他先垫了。', '以后怎么办，账里只写到你还没想好。', '她提没提过钱，账里看不出来。',
        '你们在店门口边看剧边吃板栗，快关门时他说他来点。保安来撵人，他吵了起来。你们在店门口边看电视剧边吃板栗，快关门时他说他来点。']) withoutKeys(t, const {}),
    ], ['你猜他是故意的，这个只是你的估计。', '面试邀请来了，你先列会被追问的地方。', '', '店里账上没钱，他先垫了。', '以后怎么办。', '她提没提过钱。', '你们在店门口边看剧边吃板栗，快关门时他说他来点。保安来撵人，他吵了起来。']);
  });

  test('材料：账上和 TA 有关的事、和别人的关系、用户自己的认识、划掉的结论；别人的事不进来；指纹不随日子变、随认识变', () async {
    final c1 = await card('和小张、老王吃饭。', {'pa': p, 'pb': p}, at: DateTime.utc(2026, 11, 20, 4).millisecondsSinceEpoch), c2 = await card('小张帮我搬家。', {'pa': p}), c3 = await card('老王一个人去钓鱼。', {'pb': p});
    await event(c1, '老王请小张和你吃饭', ['pb'], to: ['pa', 'me'], date: '2026-11-20');
    await event(c1, '小张是老王的表弟', ['pa'], to: ['pb'], date: '2026-11-20', kind: 'relation');
    await event(c2, '小张借走你两万，一直没还', ['pa'], weight: 4, guess: '小张是故意的', feel: [{'word': '憋屈', 'said': true, 'quote': '憋屈'}]);
    await event(c3, '老王一个人去钓鱼', ['pb'], to: []);
    await s.x("INSERT INTO notes (id,logical_date,card_id,about,a_person_id,b_person_id,text,quote,created_utc_ms) "
        "VALUES ('p1','2026-11-20',?,'pair','pa','pb','老王请客','和小张、老王吃饭',1)", [c1]);
    await s.x("INSERT INTO pair_stories (pair_key,a_person_id,b_person_id,label,how,now,tone,story,note_ids_json,source_hash,generated_utc_ms,model,prompt_version) "
        "VALUES ('pa|pb','pa','pb','老请客','event','轮流请','good','老王常请小张吃饭','[\"p1\"]','h',1,'m','v')");
    await peopleCommands(s).setPairLabel('pa', 'pb', '饭友');
    await s.x("INSERT INTO person_groups (id,name,position,created_utc_ms) VALUES ('g1','大学',0,1)");
    await s.x("INSERT INTO person_group_members (id,group_id,person_id,position,created_utc_ms) VALUES ('gm1','g1','pa',0,1)");
    await s.x("INSERT INTO user_relations (relation_key,a_person_id,b_person_id,kind,directed,period,state,created_utc_ms) "
        "VALUES ('u1','me','pa','classmate',0,'current','active',1)");
    await s.x("INSERT INTO person_aliases (id,person_id,alias,alias_norm,scope,source,created_utc_ms) VALUES ('a1','pa','张哥','张哥','global','user',1)");
    await s.x("INSERT INTO person_fields (id,person_id,label,value,position,created_utc_ms) VALUES ('f1','pa','生日','3月5日',0,1)");
    await s.x("INSERT INTO person_tags (id,person_id,tag,created_utc_ms) VALUES ('t1','pa','靠谱',1)");
    await s.x("INSERT INTO person_notes (id,person_id,text,created_utc_ms,input_utc_ms,input_tz) VALUES ('n1','pa','大学室友',1,?,'Asia/Shanghai'), "
        "('n0','pa','话不多',1,NULL,NULL)", [DateTime.utc(2026, 11, 21, 4).millisecondsSinceEpoch]);
    await s.x("INSERT INTO portrait_revocations (id,person_id,text,created_utc_ms) VALUES ('rv','pa','迁就型',1)");
    final x = (await input('pa'))!;
    expect(x.message, startsWith('画像对象：小张（性别没填），和用户的关系：同学，圈子：大学\n这次写：短版\n程序数的：账上有 2 件事和 小张 有关，来自 2 天，2026-11-20 到 2026-11-28\n\n'
        '账（按日期）：\n[f01] 2026-11-20 分量2 亲历｜老王 → 小张、你｜老王请小张和你吃饭｜原话：「老王请小张和你吃饭」\n'
        '[f02] 2026-11-28 分量4★ 亲历｜小张 → 你｜小张借走你两万，一直没还｜你的感受：憋屈｜只是你猜的：小张是故意的｜原话：「小张借走你两万，一直没还」\n'));
    for (final line in [
      '- 和老王：用户标的：饭友；老请客（现在轮流请）（见 f01）。老王常请小张吃饭',
      '- 也叫：张哥',
      '- 资料：生日：3月5日',
      '- 标签：靠谱',
      '看法（按写下的时间，前后变了的以较新的为准）：\n[n1] 1970-01-01 08:00 写：话不多\n[n2] 2026-11-21 12:00 写：大学室友',
      '用户说不对的（不要再写，也不要换个说法再写）：\n- 迁就型',
      '关于用户自己：还没有自画像',
    ]) {
      expect(x.message, contains(line));
    }
    expect([x.level, x.words['n2'], x.names['老王'], x.events['f02']!.cardId], [PortraitLevel.card, (text: '大学室友', date: '2026-11-21', mine: true), 'pb', c2]);
    expect(x.message, isNot(contains('钓鱼')));
    clock.advance(const Duration(days: 3));
    expect((await input('pa'))!.hash, x.hash); // 指纹不随日子变
    await s.x("INSERT INTO person_tags (id,person_id,tag,created_utc_ms) VALUES ('t2','pa','爱运动',2)");
    final y = (await input('pa'))!;
    expect([y.hash == x.hash, y.own == x.own], [false, false]);
    expect([await input('pc'), await input('me')], [null, null]); // 没有卡片
    expect([for (final (w, d) in const [([2, 5], 2), ([2, 2, 3], 3), ([3, 3, 3], 1), ([1, 1, 4], 1), ([2, 2, 2, 2, 2, 2], 2), ([2, 2, 2, 2, 2, 2], 3)]) portraitLevelOf(w, d).name], ['card', 'card', 'short', 'short', 'short', 'full']);
  });

  test('两件事以下：不请求模型，照账上原样列出来；多记到几件就重写', () async {
    final c = await card('小张起床动静很大，吵死了。', {'pa': p});
    await requestPortrait(s, 'pa', tzName: tz);
    await drainNotes();
    await event(c, '小张早上起床动静很大，把你吵醒', ['pa'], feel: [{'word': '生气', 'said': true, 'quote': '吵死了'}, {'word': '委屈', 'said': false, 'quote': '吵死了'}]);
    expect(await runner.runNext(), JobRunResult.done);
    expect(fake.calls, isEmpty);
    final v = await readPortraitView(s, 'pa');
    expect([v.plain, v.first, v.parts('events')], [true, '', [{'text': '小张早上起床动静很大，把你吵醒', 'date': '2026-11-28', 'cards': [c], 'feel': '生气'}]]);
    final x = (await input('pa'))!, row = (await s.q('SELECT * FROM person_portraits')).single;
    expect(portraitDue(row, x, s.now), isFalse);
    await event(c, '小张给你带了早饭', ['pa']);
    expect(portraitDue(row, (await input('pa'))!, s.now), isTrue);
  });

  test('校验：编号换成卡片 id 和你自己的话；没有依据的、不是 TA 做的、把别人的事安过来的、划掉过的、不认识的人都丢掉；猜的要有账上的猜测撑着；★ 没写到的列出来', () {
    LedgerEntry e(String card, List<String> who, List<String> to, String text, {int weight = 3, String guess = '', String known = '亲历'}) => LedgerEntry(
        id: card, cardId: card, date: '2026-11-20', kind: 'happen', text: text, quote: '', weight: weight, who: who, to: to, known: known, teller: '', think: '', did: '', now: '', guess: guess, feel: const []);
    PortraitInput x({PortraitLevel level = PortraitLevel.full}) => PortraitInput(personId: 'pa', name: '小张', hash: 'h', own: 'o', message: '', level: level, revisions: const {'A': 1, 'B': 1}, events: {
          'f01': e('A', ['pa'], ['me'], '小张说他来帮你搬家'), 'f02': e('B', ['pb'], ['pa'], '老王拉小张去打牌'), 'f03': e('C', ['pa'], ['me'], '小张借走两万', weight: 5, guess: '他是故意的'), 'f04': e('D', ['pa'], ['me'], '小张爱赖账', known: '我猜'),
          'f05': e('E', ['me'], ['pb'], '你和老王吵了一架，小张的婚礼没去', weight: 5),
        }, words: const {'u1': (text: '他是我表哥', date: '2026-11-20', mine: false), 'n1': (text: '靠得住', date: '2026-11-21', mine: true)}, names: const {'老王': 'pb', '妈妈': 'pc'});
    final raw = portrait(heavy: [
      {...part('他借走你两万。', ['f03'], title: '两万块'), 'guess': '他是故意的（f03）'},
      {...part('他来帮你搬家。', ['f01'], title: '搬家'), 'guess': '模型自己猜的'},
      part('你和老王吵了一架。', ['f05'], title: '只是提到他'),
    ], person: [
      part('你一开口，他就来了（f01、n1）。戴着 N95。', ['f01', 'n1', 'f09'], title: '叫一声就到'),
      part('他是你表哥。', ['u1'], title: '自家人'),
      part('老王拉他去打牌。', ['f02'], title: '是老王做的'),
      part('他赖账。', ['f04'], title: '只是你猜的'),
      part('没有依据。', ['f09'], title: '没依据'),
      part('他和妈妈吵架。', ['f01'], title: '安错了人'),
      part('划掉过的话', ['f01'], title: '划掉过'),
    ], faces: [part('他被老王拉去打牌。', ['f02'], who: '老王（他同学）'), part('不认识', ['f02'], who: '路人')], us: {
      'path': [part('一起搬家', ['f01'])], 'text': '他总在。', 'from': ['f01', 'f02'],
    }, his: part('他说〔小张〕忙不过来。', ['f01'])).raw;
    final r = checkPortrait(raw, x(), revoked: {'划掉过的话'});
    expect(r.structural, isEmpty);
    final p = r.portrait!;
    expect([p['v'], p['level'], p['own'], p['words'], p['first']], [4, 'full', 'o', ['说来就来'], {'text': '他拎着两袋橘子站在楼下。', 'cards': ['A']}]);
    expect(p['heavy'], [{'title': '两万块', 'guess': '他是故意的', 'text': '他借走你两万。', 'cards': ['C']}, {'title': '搬家', 'text': '他来帮你搬家。', 'cards': ['A']}]);
    expect(p['person'], [
      {'title': '叫一声就到', 'text': '你一开口，他就来了。戴着 N95。', 'cards': ['A'], 'said': [{'text': '靠得住', 'date': '2026-11-21', 'mine': true}]},
      {'title': '自家人', 'text': '他是你表哥。', 'cards': <String>[], 'said': [{'text': '他是我表哥', 'date': '2026-11-20', 'mine': false}]},
    ]);
    expect(p['faces'], [{'who': '老王', 'id': 'pb', 'text': '他被老王拉去打牌。', 'cards': ['B']}]);
    expect(p['us'], {'path': [{'text': '一起搬家', 'cards': ['A']}], 'text': '他总在。', 'cards': ['A', 'B']});
    expect([(p['eyes'] as Map).keys, p['his_side'], p.containsKey('thinking')], [['yours'], '他说忙不过来。', false]);
    expect(r.wants.single, allOf(contains('写到了妈妈'), contains('换对依据')));
    // 短版：只留几栏；没有他说过的话，"站在他那边"不要；★ 的事没写到要说
    final s1 = checkPortrait(portrait(faces: [part('他被老王拉去打牌。', ['f02'], who: '老王')], his: part('他说他也难。', ['f03'])).raw, x(level: PortraitLevel.short));
    expect([s1.portrait!['faces'], s1.portrait!['his_side'], s1.wants.single], [isEmpty, '', contains('f03（小张借走两万）')]);
    expect(checkPortrait(portrait(first: '').raw, x()).structural.single, contains('first.text'));
    expect(checkPortrait('x', x()).structural, isNotEmpty);
  });

  test('什么时候更新：旧写法、你说了新的、依据的卡片没了、够写长一点了、多（或改过）3 张卡、满 14 天有新卡；只是关系网变了不重写；一张卡都没了就不留', () async {
    final first = await three(), x = (await input('pa'))!;
    Row stored({String version = personPortraitPromptVersion, String? own, List<String>? cards, String hash = 'h', String level = 'short'}) => {
          'prompt_version': version, 'source_hash': hash, 'generated_utc_ms': s.now, 'card_ids_json': '[]',
          'portrait_json': jsonEncode({'own': own ?? x.own, 'level': level, 'seen': {for (final c in cards ?? first) c: 1}}),
        };
    Future<bool> due(Row? r, {int days = 0}) async => portraitDue(r, (await input('pa'))!, s.now + days * 86400000);
    expect([await due(null), await due(stored(version: 'person_portrait_v3')), await due(stored(own: '别的')), await due(stored(cards: ['没了', ...first])), await due(stored(level: 'card'))], everyElement(isTrue));
    expect([await due(stored(hash: x.hash), days: 99), await due(stored(), days: 99)], everyElement(isFalse)); // 没有新卡片
    await peopleCommands(s).setPairLabel('pa', 'pb', '饭友');
    await card('小张又来了。', {'pa': p});
    expect([await due(stored()), await due(stored(), days: 13), await due(stored(), days: 14)], [false, false, true]);
    await card('小张还来。', {'pa': p});
    await cards.editCard(first.first, '小张来了，改过。', expectedRevision: 1);
    await markObserved(s, first.first, revision: 2);
    await s.x('UPDATE card_people SET card_revision=2 WHERE card_id=?', [first.first]);
    expect(await due(stored()), isTrue);
    await requestPortrait(s, 'pa', tzName: tz);
    await drainNotes();
    expect(await runner.runNext(), JobRunResult.done);
    await s.x('UPDATE cards SET deleted_utc_ms=1, purge_after_utc_ms=2');
    await enqueuePortraits(s, tzName: tz, force: false);
    expect(await s.q('SELECT 1 FROM person_portraits'), isEmpty);
  });

  test('"现在分析"：先等关系抽取做完；写入画像（编号换成 id）；内容没变也重做；自动任务指纹没变不调模型', () async {
    final cs = await three();
    expect(await requestPortrait(s, 'pa', tzName: tz), isTrue);
    await s.x("INSERT INTO processing_jobs (id,kind,subject_id,idempotency_key,state,stage,created_utc_ms) VALUES ('j1','day_relations','2026-11-29','k','queued','x',1)");
    expect(await runner.runNext(), isNull); // 记账还有任务
    await s.x("DELETE FROM processing_jobs WHERE id='j1'");
    fake.replies.add(portrait());
    expect(await runner.runNext(), JobRunResult.done);
    expect(fake.calls.single.single['content'], startsWith('画像对象：小张'));
    final row = (await s.q('SELECT * FROM person_portraits WHERE person_id=?', ['pa'])).single;
    expect(row['model'], 'fable');
    expect(jsonDecode(row['card_ids_json'] as String), cs);
    final saved = jsonDecode(row['portrait_json'] as String) as Map;
    expect([saved['v'], (saved['person'] as List).single], [4, {'title': '叫一声就到', 'text': '你一开口，他就来了。', 'cards': [cs.first]}]);

    expect(await requestPortrait(s, 'pa', tzName: tz), isTrue);
    fake.replies.add(portrait());
    expect(await runner.runNext(), JobRunResult.done);
    expect(fake.calls, hasLength(2));
    // 重写时带上一版，卡片换回这次的编号
    expect(fake.calls.last.single['content'], allOf(contains('这次新增或改过的事：没有'), contains('"title":"叫一声就到","text":"你一开口，他就来了。","from":["f01"]')));

    await s.tx(() => personPortraitQueue(s).enqueue('pa', idempotencyKey: '$personPortraitKind:pa', stage: portraitAuto));
    expect(await runner.runNext(), JobRunResult.done);
    expect(fake.calls, hasLength(2));

    // 那张卡上的事重记过了：依据它的旧段落不带，免得改对了又被抄错
    await s.x("UPDATE notes SET text='其实是老王帮你搬的' WHERE about='event' AND card_id=?", [cs.first]);
    expect(await requestPortrait(s, 'pa', tzName: tz), isTrue);
    fake.replies.add(portrait());
    expect(await runner.runNext(), JobRunResult.done);
    expect(fake.calls.last.single['content'], allOf(contains('上一版画像'), isNot(contains('叫一声就到'))));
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
    await three();
    await requestPortrait(s, 'pa', tzName: tz);
    fake.replies.addAll([(error: null, raw: {'words': []}), (error: null, raw: {'words': []})]);
    expect(await runner.runNext(), JobRunResult.retry);
    expect(fake.calls, hasLength(2));
    expect(fake.calls.last.last['content'], contains('first.text 不能为空'));
  });

  test('没按格式交、★ 的事没写到：照着缺的返修一次；一段都没留下的不发布', () async {
    final cs = await three();
    await event(cs.last, '小张借走你两万', ['pa'], weight: 4);
    final x = (await input('pa'))!, whole = (portrait().raw as Map).cast<String, Object?>();
    final broken = {...whole, 'person': [{'title': '叫一声就到', 'text': '你一开口，他就来了。'}]}..remove('us')..remove('eyes');
    expect(schemaGaps(broken, personPortraitSchema), ['person 第 1 条缺少 from', '缺少 us', '缺少 eyes']);
    expect(schemaGaps(whole, personPortraitSchema), isEmpty);
    expect(checkPortrait(broken, x).structural.single, startsWith('person 至少写一段'));
    expect(checkPortrait(broken, x, revoked: {'你一开口，他就来了。'}).structural, isEmpty, reason: '用户自己划掉的');
    fake.replies.addAll([(error: null, raw: broken), portrait(heavy: [part('他借走你两万。', ['f04'], title: '两万块')])]);
    await requestPortrait(s, 'pa', tzName: tz);
    expect(await runner.runNext(), JobRunResult.done);
    expect(fake.calls.last.last['content'], allOf(contains('- person 至少写一段'), contains('★ 的事还没写到'), contains('- person 第 1 条缺少 from\n- 缺少 us\n- 缺少 eyes')));
    expect((await readPortraitView(s, 'pa')).parts('heavy').single['title'], '两万块');
  });

  test('换句子：按原文的位置一次换完，重叠的只用大的那条，换进去的不会再被改；原话和草稿不动；说"材料""用户"的挑出来', () {
    final raw = {
      'thinking': '他带你看铺面。',
      'first': {'text': '他带你看铺面。他想了很久。他带你看铺面。'},
      'voices': [{'quote': '我终于像要长干下去的人了', 'who': '师父'}],
      'words': ['细', '话少'],
      'us': {'text': '他先问价钱，再轻轻摇头。'},
      'unseen': ['材料里还看不到他对钱怎么看', '他问用户敢不敢。他走了。'],
    };
    final r = applyEdits(raw, {'edits': [
      {'old': '他想了很久。', 'why': '', 'new': '后来他带你看铺面。'},
      {'old': '他带你看铺面。', 'why': '', 'new': '半个月后他带你看铺面。'},
      {'old': '看铺面。他想了很久。', 'why': '', 'new': '看铺面。'},
      {'old': '我终于像要长干下去的人了', 'why': '', 'new': '你终于像要长干下去的人了'},
      {'old': '细', 'why': '', 'new': '细心'},
      {'old': '再轻轻摇头', 'why': '', 'new': ''},
    ]});
    // 最重的事里，材料撑得住的句子不让删；撑不住的照删，别的栏照删
    final h = applyEdits({'heavy': [{'title': '钱', 'text': '去年他瞒着你把客户接走了。他站在门口抽烟。这件事你没放下。'}], 'us': {'text': '去年他瞒着你把客户接走了。你们很好。'}}, {'edits': [
      {'old': '去年他瞒着你把客户接走了。', 'why': '', 'new': ''},
      {'old': '他站在门口抽烟。', 'why': '', 'new': ''},
    ]}, material: '[f01] 2026-11-20 去年韩磊瞒着你把最大的客户接走了，你气得一宿没睡').raw;
    expect([((h['heavy'] as List).single as Map)['text'], (h['us'] as Map)['text']], ['去年他瞒着你把客户接走了。这件事你没放下。', '你们很好。']);
    expect([(r.raw['first'] as Map)['text'], (r.raw['us'] as Map)['text']], ['他带你看铺面。半个月后他带你看铺面。', '他先问价钱。']);
    expect([(r.raw['voices'] as List).single['quote'], r.raw['words'], r.raw['thinking']], ['我终于像要长干下去的人了', ['细心', '话少'], raw['thinking']]);
    expect(oddWords(raw), ['正文里有"材料"这样的说法：材料里还看不到他对钱怎么看', '正文里有"用户"这样的说法：他问用户敢不敢']);
  });

  test('写完逐句校对：带着材料、草稿以外的整份和程序丢掉的那几条去；只换点到的句子，删光的那段去掉；校对没成、改完不合格就用校对前的', () async {
    await three();
    final proof = FakeTaskModel('fable');
    runner = PersonPortraitRunner(s, fake, proof: proof, tzName: tz);
    Future<Map> once(ModelReply reply) async {
      fake.replies.add(portrait(
          person: [part('你一开口，他就来了。他从小就这样。', ['f01'], title: '叫一声就到'), part('他等了很多年。', ['f01'], title: '编的'), part('他很孤独。', [], title: '没依据的')]));
      proof.replies.add(reply);
      await requestPortrait(s, 'pa', tzName: tz);
      expect(await runner.runNext(), JobRunResult.done);
      return jsonDecode((await s.q("SELECT portrait_json FROM person_portraits WHERE person_id='pa'")).single['portrait_json'] as String) as Map;
    }

    Map edit(String old, String now) => {'old': old, 'why': '对不上', 'new': now};
    var saved = await once((error: null, raw: {'edits': [edit('他从小就这样。', ''), edit('他等了很多年。', ''), edit('说来就来', '叫了就来'), edit('他', '她'), edit('抄错的一句', '不会用上')]}));
    expect([saved['words'], for (final x in saved['person'] as List) x['text']], [['叫了就来'], '你一开口，他就来了。']);
    final sent = proof.calls.single.single['content'] as String;
    expect(sent, allOf(startsWith('材料：\n画像对象：小张'), contains('\n\n要校对的画像：\n{"words"'), contains('\n\n程序查出来的：\n- "他这个人"这段引的都不是小张自己做的、说的：没依据的\n- 「他拎着两袋橘子站在楼下」这句在材料里几乎找不到影子')));
    expect(sent, isNot(contains('"thinking"')));
    for (final bad in <ModelReply>[(error: ProviderErrorKind.unavailable, raw: null), (error: null, raw: {'edits': [edit('他拎着两袋橘子站在楼下。', '')]})]) {
      saved = await once(bad);
      expect([saved['first']['text'], (saved['person'] as List).length], ['他拎着两袋橘子站在楼下。', 2], reason: '一眼删空了就不合格：用校对前那份');
    }
  });

  group('每晚 23 点的批次', () {
    test('到点判断：上次批次早于最近一个 23 点就做；从没做过也做', () {
      int sh(int d, int h) => DateTime.utc(2026, 11, d, h - 8).millisecondsSinceEpoch; // 上海墙上时间
      expect(portraitBatchDue(null, sh(28, 9), tz), isTrue);
      expect(portraitBatchDue(sh(27, 23) + 60000, sh(28, 22), tz), isFalse);
      expect(portraitBatchDue(sh(27, 23) + 60000, sh(28, 23) + 1, tz), isTrue);
      expect(portraitBatchDue(sh(27, 22), sh(28, 9), tz), isTrue); // 昨晚 23 点没开着，今早打开补做
    });

    test('只排有卡片、该更新的人；同一晚不重复；第二天多了三张卡只重做那个人', () async {
      await card('和小张、老王吃饭。', {'pa': p, 'pb': 'mentioned'});
      fake.always = portrait();
      expect(await runPortraitBatchIfDue(s, tzName: tz), 2); // 妈妈没有卡片
      await drainNotes();
      while (await runner.runNext() != null) {}
      expect((await s.q('SELECT 1 FROM person_portraits')).length, 2);
      expect(await runPortraitBatchIfDue(s, tzName: tz), isNull);
      clock.advance(const Duration(hours: 14, minutes: 30)); // 当晚 23:30
      expect(await runPortraitBatchIfDue(s, tzName: tz), 0);
      for (final x in ['早上', '中午', '晚上']) {
        await card('小张$x请我喝咖啡。', {'pa': p});
      }
      clock.advance(const Duration(days: 1));
      expect(await runPortraitBatchIfDue(s, tzName: tz), 1);
      await drainNotes();
      while (await runner.runNext() != null) {}
      expect(await s.q("SELECT subject_id FROM processing_jobs WHERE kind='person_portrait' ORDER BY rowid DESC LIMIT 1"), [{'subject_id': 'pa'}]);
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
