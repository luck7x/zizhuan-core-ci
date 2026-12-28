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
import 'package:zizhuan_core/people/src/network/person_network.dart';
import 'package:zizhuan_core/people/src/network/notes_runner.dart';
import 'package:zizhuan_core/people/src/portrait/portrait_check.dart';
import 'package:zizhuan_core/people/src/ai/person_network_assets.dart' show personPortraitPromptVersion, personPortraitSchema;
import 'package:zizhuan_core/people/src/pronouns/pronoun_runner.dart';
import 'package:zizhuan_core/people/src/portrait/portrait_input.dart';
import 'package:zizhuan_core/people/src/portrait/portrait_jobs.dart';
import 'package:zizhuan_core/people/src/portrait/portrait_proof.dart';
import 'package:zizhuan_core/people/src/portrait/portrait_runner.dart';

import '../support/fake_task_model.dart';
import '../support/people_source.dart' show markObserved;

const tz = 'Asia/Shanghai';

Map<String, Object?> part(String text, List<String> from, {String? title, String? who}) => {'title': ?title, 'who': ?who, 'text': text, 'from': from};

ModelReply portrait({List<Map<String, Object?>>? person, String first = '他拎着两袋橘子站在楼下。', List<Map<String, Object?>> faces = const [], Map<String, Object?>? us, List<Map<String, Object?>>? did,
        List<String> changed = const []}) => (
      error: null,
      raw: {
        'sorted': {'did': did ?? [{'what': '帮你搬家', 'from': ['c01', 'c02', 'c03', 'u1']}], 'said': [], 'yours': [], 'others': []},
        'thinking': {'when_then': [], 'triggers': [], 'ordinary': [], 'contrast': [], 'wants': [], 'lens': []},
        'words': ['说来就来', '这个词实在是太长了不要'],
        'first': {'text': first, 'from': ['c01']},
        'person': person ?? [part('你一开口，他就来了（c01）。', ['c01'], title: '叫一声就到')],
        'faces': faces,
        'us': us ?? {'path': [], 'text': '', 'from': []},
        'eyes': {'yours': part('你觉得他靠得住。', ['c01']), 'others': part('', []), 'facts': part('', []), 'why': part('', [])},
        'his_side': '',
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
    expect(x.message, startsWith('画像对象：小张（性别没填），和用户的关系：同学，圈子：大学、球队\n'
        '程序数的：出现在 2 张卡片里（在场 2 张），第一次 2026-11-20，最近 2026-11-28；放进来的里有 0 张是夜里十点以后写的；常同时出现的人：老王 1 次\n\n'
        '日记里写到 小张 的卡片（按时间）：\n'
        '[c01] 2026-11-20 12:00（小张：在场；同卡还有：老王）\n和小张、老王吃饭。\n[c02] 2026-11-28 09:00（小张：在场）\n小张帮我搬家。\n'));
    for (final line in [
      '- 和老王：用户标的：饭友；老请客（现在轮流请）（见 c01）。老王常请小张吃饭',
      '- 也叫：张哥',
      '- 资料：生日：3月5日',
      '- 标签：靠谱',
      '看法（按写下的时间，前后变了的以较新的为准）：\n[n1] 1970-01-01 08:00 写：话不多\n[n2] 2026-11-21 12:00 写：大学室友',
      '用户说不对的（不要再写，也不要换个说法再写）：\n- 迁就型',
      '关于用户自己：还没有自画像',
    ]) {
      expect(x.message, contains(line));
    }
    expect([x.words['n2'], x.names['老王']], [(text: '大学室友', date: '2026-11-21', mine: true), 'pb']);
    expect(x.message, isNot(contains('钓鱼')));
    expect(x.cardIds['c01'], c1);
    clock.advance(const Duration(days: 3));
    expect((await input('pa'))!.hash, x.hash); // 指纹不随日子变
    await s.x("INSERT INTO person_tags (id,person_id,tag,created_utc_ms) VALUES ('t2','pa','爱运动',2)");
    final y = (await input('pa'))!;
    expect([y.hash == x.hash, y.own == x.own], [false, false]);
    expect(await input('pc'), isNull); // 没有卡片
    expect(await input('me'), isNull);
  });

  test('校验：编号换成卡片 id 和你自己的话；没有依据的、只有你的感受撑着的、划掉过的、不认识的人都丢掉；正文清编号；没有一眼要返修', () {
    const x = PortraitInput(personId: 'pa', name: '小张', hash: 'h', own: 'o', message: '', cardIds: {'c01': 'A', 'c02': 'B'}, revisions: {'A': 1, 'B': 1},
        words: {'u1': (text: '他是我表哥', date: '2026-11-20', mine: false), 'n1': (text: '靠得住', date: '2026-11-21', mine: true)}, names: {'老王': 'pb'});
    final r = checkPortrait(portrait(did: [{'what': '搬家', 'from': ['c01', 'u1']}], person: [
      part('你一开口，他就来了（c01、n1）。戴着 N95。', ['c01', 'n1', 'c09'], title: '叫一声就到'),
      part('他是你表哥。', ['u1'], title: '自家人'),
      part('他让人安心。', ['n1'], title: '只有你的感受'),
      part('没有依据。', ['c09'], title: '没依据'),
      part('划掉过的话', ['c01'], title: '划掉过'),
    ], faces: [part('他话多起来。', ['c02'], who: '老王'), part('不认识', ['c02'], who: '路人')], us: {
      'path': [part('一起搬家', ['c01'])], 'text': '他总在。', 'from': ['c02'],
    }).raw, x, revoked: {'划掉过的话'});
    expect(r.structural, isEmpty);
    final p = r.portrait!;
    expect([p['v'], p['own'], p['words'], p['first']], [3, 'o', ['说来就来'], {'text': '他拎着两袋橘子站在楼下。', 'cards': ['A']}]);
    expect(p['person'], [
      {'title': '叫一声就到', 'text': '你一开口，他就来了。戴着 N95。', 'cards': ['A'], 'said': [{'text': '靠得住', 'date': '2026-11-21', 'mine': true}]},
      {'title': '自家人', 'text': '他是你表哥。', 'cards': <String>[], 'said': [{'text': '他是我表哥', 'date': '2026-11-20', 'mine': false}]},
    ]);
    expect(p['faces'], [{'who': '老王', 'id': 'pb', 'text': '他话多起来。', 'cards': ['B']}]);
    expect(p['us'], {'path': [{'text': '一起搬家', 'cards': ['A']}], 'text': '他总在。', 'cards': ['B']});
    expect((p['eyes'] as Map).keys, ['yours']);
    expect(p.containsKey('sorted') || p.containsKey('thinking'), isFalse);
    expect(r.dropped, hasLength(2));
    expect(checkPortrait(portrait(first: '').raw, x).structural.single, contains('first.text'));
    expect(checkPortrait('x', x).structural, isNotEmpty);
  });

  test('什么时候更新：旧写法、你说了新的、依据的卡片没了、多（或改过）3 张卡、满 14 天有新卡；只是关系网变了不重写；一张卡都没了就不留', () async {
    final first = [for (var i = 0; i < 2; i++) await card('小张来了 $i。', {'pa': p, 'pb': p})];
    final x = (await input('pa'))!;
    Row stored({String version = personPortraitPromptVersion, String? own, List<String>? cards, String hash = 'h'}) => {
          'prompt_version': version, 'source_hash': hash, 'generated_utc_ms': s.now, 'card_ids_json': '[]',
          'portrait_json': jsonEncode({'own': own ?? x.own, 'seen': {for (final c in cards ?? first) c: 1}}),
        };
    Future<bool> due(Row? r, {int days = 0}) async => portraitDue(r, (await input('pa'))!, s.now + days * 86400000);
    expect([await due(null), await due(stored(version: 'person_portrait_v2')), await due(stored(own: '别的')), await due(stored(cards: ['没了', ...first]))], everyElement(isTrue));
    expect([await due(stored(hash: x.hash), days: 99), await due(stored(), days: 99)], everyElement(isFalse)); // 没有新卡片
    await peopleCommands(s).setPairLabel('pa', 'pb', '饭友');
    await card('小张又来了。', {'pa': p});
    expect([await due(stored()), await due(stored(), days: 13), await due(stored(), days: 14)], [false, false, true]);
    await card('小张还来。', {'pa': p});
    await cards.editCard(first.first, '小张来了，改过。', expectedRevision: 1);
    await markObserved(s, first.first, revision: 2);
    await s.x('UPDATE card_people SET card_revision=2 WHERE card_id=?', [first.first]);
    expect(await due(stored()), isTrue);
    fake.always = portrait();
    await requestPortrait(s, 'pa', tzName: tz);
    await drainNotes();
    expect(await runner.runNext(), JobRunResult.done);
    await s.x('UPDATE cards SET deleted_utc_ms=1, purge_after_utc_ms=2');
    await enqueuePortraits(s, tzName: tz, force: false);
    expect(await s.q('SELECT 1 FROM person_portraits'), isEmpty);
  });

  test('"现在分析"：先等关系抽取做完；写入画像（编号换成 id）；内容没变也重做；自动任务指纹没变不调模型', () async {
    final c1 = await card('和小张、老王吃饭。', {'pa': p, 'pb': p});
    expect(await requestPortrait(s, 'pa', tzName: tz), isTrue);
    expect(await runner.runNext(), isNull); // 关系抽取还有任务
    await drainNotes();
    fake.replies.add(portrait());
    expect(await runner.runNext(), JobRunResult.done);
    expect(fake.calls.single.single['content'], startsWith('画像对象：小张'));
    final row = (await s.q('SELECT * FROM person_portraits WHERE person_id=?', ['pa'])).single;
    expect(row['model'], 'fable');
    expect(jsonDecode(row['card_ids_json'] as String), [c1]);
    final saved = jsonDecode(row['portrait_json'] as String) as Map;
    expect([saved['v'], (saved['person'] as List).single], [3, {'title': '叫一声就到', 'text': '你一开口，他就来了。', 'cards': [c1]}]);

    expect(await requestPortrait(s, 'pa', tzName: tz), isTrue);
    fake.replies.add(portrait());
    expect(await runner.runNext(), JobRunResult.done);
    expect(fake.calls, hasLength(2));
    // 重写时带上一版，卡片换回这次的编号
    expect(fake.calls.last.single['content'], allOf(contains('这次新增的卡片：没有'), contains('"title":"叫一声就到","text":"你一开口，他就来了。","from":["c01"]')));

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
    fake.replies.addAll([(error: null, raw: {'words': []}), (error: null, raw: {'words': []})]);
    expect(await runner.runNext(), JobRunResult.retry);
    expect(fake.calls, hasLength(2));
    expect(fake.calls.last.last['content'], contains('first.text 不能为空'));
  });

  test('没按格式交：缺栏、缺依据的照着缺的返修一次；够写却一段都没留下的不发布；人名带括号、猜的那段写成一组的也认', () async {
    for (var i = 0; i < 3; i++) {
      await card('小张帮我搬第 $i 次家，老王也在。', {'pa': p, 'pb': p});
    }
    final x = (await input('pa'))!, whole = (portrait().raw as Map).cast<String, Object?>();
    final broken = {...whole, 'person': [{'title': '叫一声就到', 'text': '你一开口，他就来了。'}]}..remove('us')..remove('eyes');
    expect(schemaGaps(broken, personPortraitSchema), ['person 第 1 条缺少 from', '缺少 us', '缺少 eyes']);
    expect(schemaGaps(whole, personPortraitSchema), isEmpty);
    expect(checkPortrait(broken, x).structural.single, startsWith('person 至少写两段'));
    expect(checkPortrait(broken, x, revoked: {'你一开口，他就来了。'}).structural, isEmpty, reason: '用户自己划掉的');
    final odd = checkPortrait({...whole, 'his_side': {'text': '也许他〔小张〕也累。', 'from': []}, 'faces': [part('他话多。', ['c01'], who: '老王（他同学）')]}, x).portrait!;
    expect([odd['his_side'], (odd['faces'] as List).single['who']], ['也许他也累。', '老王']);

    fake.replies.addAll([(error: null, raw: broken), portrait()]);
    await requestPortrait(s, 'pa', tzName: tz);
    await drainNotes();
    expect(await runner.runNext(), JobRunResult.done);
    expect(fake.calls.last.last['content'], allOf(contains('- person 至少写两段'), contains('- person 第 1 条缺少 from\n- 缺少 us\n- 缺少 eyes')));
  });

  test('换句子：按原文的位置一次换完，重叠的只用大的那条，换进去的不会再被改；原话和草稿不动；说"材料""用户"的挑出来', () {
    final raw = {
      'thinking': {'lens': ['他带你看铺面。']},
      'first': {'text': '他带你看铺面。他想了很久。他带你看铺面。'},
      'voices': [{'quote': '我终于像要长干下去的人了', 'who': '师父'}],
      'words': ['细', '话少'],
      'unseen': ['材料里还看不到他对钱怎么看', '他问用户敢不敢。他走了。'],
    };
    final r = applyEdits(raw, {'edits': [
      {'old': '他想了很久。', 'why': '', 'new': '后来他带你看铺面。'},
      {'old': '他带你看铺面。', 'why': '', 'new': '半个月后他带你看铺面。'},
      {'old': '看铺面。他想了很久。', 'why': '', 'new': '看铺面。'},
      {'old': '我终于像要长干下去的人了', 'why': '', 'new': '你终于像要长干下去的人了'},
      {'old': '细', 'why': '', 'new': '细心'},
    ]});
    expect((r.raw['first'] as Map)['text'], '他带你看铺面。半个月后他带你看铺面。');
    expect([(r.raw['voices'] as List).single['quote'], r.raw['words'], r.raw['thinking']], ['我终于像要长干下去的人了', ['细心', '话少'], raw['thinking']]);
    expect(oddWords(raw), ['正文里有"材料"这样的说法：材料里还看不到他对钱怎么看', '正文里有"用户"这样的说法：他问用户敢不敢']);
  });

  test('写完逐句校对：带着材料、草稿以外的整份和程序丢掉的那几条去；只换点到的句子，删光的那段去掉；校对没成、改完不合格就用校对前的', () async {
    await card('小张帮我搬家。', {'pa': p});
    final proof = FakeTaskModel('fable');
    runner = PersonPortraitRunner(s, fake, proof: proof, tzName: tz);
    Future<Map> once(ModelReply reply) async {
      fake.replies.add(portrait(
          person: [part('你一开口，他就来了。他从小就这样。', ['c01'], title: '叫一声就到'), part('他等了很多年。', ['c01'], title: '编的'), part('他很孤独。', [], title: '没依据的')],
          did: [{'what': '帮你搬家', 'from': ['c01']}]));
      proof.replies.add(reply);
      await requestPortrait(s, 'pa', tzName: tz);
      await drainNotes();
      expect(await runner.runNext(), JobRunResult.done);
      return jsonDecode((await s.q("SELECT portrait_json FROM person_portraits WHERE person_id='pa'")).single['portrait_json'] as String) as Map;
    }

    Map edit(String old, String now) => {'old': old, 'why': '对不上', 'new': now};
    var saved = await once((error: null, raw: {'edits': [edit('他从小就这样。', ''), edit('他等了很多年。', ''), edit('说来就来', '叫了就来'), edit('他', '她'), edit('抄错的一句', '不会用上')]}));
    expect([saved['words'], for (final x in saved['person'] as List) x['text']], [['叫了就来'], '你一开口，他就来了。']);
    final sent = proof.calls.single.single['content'] as String;
    expect(sent, allOf(startsWith('材料：\n画像对象：小张'), contains('\n\n要校对的画像：\n{"words"'), endsWith('\n\n程序查出来的：\n- "他这个人"这段只有你的感受撑着：没依据的')));
    expect(sent, isNot(contains('"sorted"')));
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
      await card('和小张、老王吃饭。', {'pa': p, 'pb': m});
      fake.always = portrait();
      expect(await runPortraitBatchIfDue(s, tzName: tz), 2); // 妈妈没有卡片
      await drainNotes();
      while (await runner.runNext() != null) {}
      expect(fake.calls, hasLength(2));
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
      expect(fake.calls, hasLength(3));
      expect(fake.calls.last.single['content'], contains('小张晚上请我喝咖啡'));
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
