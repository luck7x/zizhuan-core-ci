// 他们之间（docs/autobiography-plan.md §7.2）：人物档案；每天读一遍（有字的卡都进、等那一天认完人、内容相同的留原 id、划掉过的不写回、
// 内容不变不重读）和它的校验；每一对写一次来龙去脉（输入、返修、指纹、记录没了删掉、还在读先不排）；一对人一个说法（你标的 → 日记里写的 →
// 圈子 → 常一起）；划掉与撤回、改成我的说法、圈子的叫法和第一次分圈子。全部虚构。
import 'dart:convert';
import 'dart:io';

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
import 'package:zizhuan_core/infra/src/commands/command_log.dart';
import 'package:zizhuan_core/people/src/ai/person_network_assets.dart';
import 'package:zizhuan_core/people/src/commands/person_profiles.dart' show readGroups;
import 'package:zizhuan_core/people/src/knowledge/archive.dart';
import 'package:zizhuan_core/people/src/network/person_network.dart';
import 'package:zizhuan_core/people/src/network/circles.dart';
import 'package:zizhuan_core/people/src/network/ledger.dart';
import 'package:zizhuan_core/people/src/network/notes_check.dart';
import 'package:zizhuan_core/people/src/network/notes_input.dart';
import 'package:zizhuan_core/people/src/network/notes_jobs.dart';
import 'package:zizhuan_core/people/src/network/notes_runner.dart';
import 'package:zizhuan_core/people/src/network/pair_edit.dart';
import 'package:zizhuan_core/people/src/network/story_input.dart';
import 'package:zizhuan_core/people/src/network/story_runner.dart';

import '../support/fake_task_model.dart';
import '../support/people_source.dart' show markObserved;

/// 模型记的一件事。
Map<String, Object?> ev(String card, List<String> who, List<String> to, String what, String quote,
        {String kind = 'happen', Object? weight = 2, String known = '亲历', String teller = '', String on = '', String think = '', String guess = '', List<Object?> feel = const []}) =>
    {'card': card, 'kind': kind, 'who': who, 'to': to, 'what': what, 'known': known, 'teller': teller, 'when': '', 'on': on, 'think': think, 'did': '', 'now': '', 'guess': guess,
      'feel': feel, 'why': '', 'strength': 2, 'weight': weight, 'quote': quote};

ModelReply day(List<Object?> events) => (error: null, raw: {'events': events});

ModelReply story(String label, {String how = 'said', String now = '', String tone = 'plain', String story = '他们的事', List<String> ids = const ['b1']}) =>
    (error: null, raw: {'label': label, 'how': how, 'now': now, 'tone': tone, 'story': story, 'ids': ids});

void main() {
  setUpAll(tzdata.initializeTimeZones);
  late AppDb db;
  late Store s;
  late CardCommands cards;
  late FakeTaskModel fake, storyFake;
  late DayNotesRunner runner;
  late PairStoryRunner stories;
  var n = 0;

  setUp(() async {
    db = assembledDb(NativeDatabase.memory());
    s = assembledStore(db, FakeClock(DateTime.utc(2026, 11, 28, 1, 30).millisecondsSinceEpoch), newId: sequentialIds('r')); // 上海 09:30
    cards = cardCommands(s);
    fake = FakeTaskModel();
    storyFake = FakeTaskModel('story-model');
    runner = DayNotesRunner(s, fake);
    stories = PairStoryRunner(s, storyFake);
    // 档案编号按确认先后：P1 小张、P2 老王、P3 妈妈、P4 小李、P5 张同学
    await s.x("INSERT INTO people (id, display_name, palette_id, is_self, confirmed_utc_ms) VALUES ('me','我',0,1,1), ('pa','小张',1,0,1), "
        "('pb','老王',2,0,2), ('pc','妈妈',3,0,3), ('pd','小李',4,0,4), ('pa2','张同学',5,0,5)");
    n = 0;
  });
  tearDown(() => db.close());

  /// 写一张已经认过人的卡：[people] 人物 id → 在场 / 提到；[minute]：上海 09:mm（同一天里排先后）。
  Future<String> card(String text, Map<String, String> people, {int minute = 0, int? at}) async {
    final c = await cards.writeCard(text, autoAnalyze: false, inputUtcMs: at ?? DateTime.utc(2026, 11, 28, 1, minute).millisecondsSinceEpoch);
    await markObserved(s, c);
    for (final MapEntry(:key, :value) in people.entries) {
      await s.x("INSERT INTO card_people (id,card_id,card_revision,observation_id,segment,person_id,role,surface,source) VALUES (?,?,1,'obs',0,?,?,?,'ai')",
          ['m${++n}', c, key, value, key]);
    }
    return c;
  }

  Future<String> date(String c) async => (await s.q('SELECT record_date FROM cards WHERE id=?', [c])).single['record_date'] as String;
  Future<List<Row>> notes() => s.q('SELECT card_id, about, a_person_id, b_person_id, kind, text, how, quote, with_json, weight, revoked_utc_ms FROM notes ORDER BY rowid');
  Future<Map<String, String>> noteIds() async => {for (final r in await s.q("SELECT id, text FROM notes WHERE about='pair'")) r['text'] as String: r['id'] as String};
  Future<Map<String, Row>> told() async => {for (final r in await s.q('SELECT * FROM pair_stories')) r['pair_key'] as String: r};
  Future<PersonNetwork> net() => readNetwork(s, today: '2026-11-28');
  Future<void> drain() async {
    while (await stories.runNext() != null) {}
  }

  /// 直接放一条记下的事 / 一段来龙去脉（只看读取时用）。
  Future<void> note(String id, String card, String a, String b, {String text = '一起吃饭'}) => s.x(
      "INSERT INTO notes (id,logical_date,card_id,about,a_person_id,b_person_id,text,how,quote,created_utc_ms) VALUES (?,'2026-11-28',?,'pair',?,?,?,'event','原话',1)",
      [id, card, a, b, text]);
  Future<void> tell(String pair, String label, {String how = 'said', String now = '', String tone = 'plain', List<String> ids = const []}) {
    final [a, b] = pair.split('|');
    return s.x('INSERT INTO pair_stories (pair_key,a_person_id,b_person_id,label,how,now,tone,story,note_ids_json,source_hash,generated_utc_ms,model,prompt_version) '
        "VALUES (?,?,?,?,?,?,?,'来龙去脉',?,'h',1,'m','v')", [pair, a, b, label, how, now, tone, jsonEncode(ids)]);
  }

  const p = 'participant', m = 'mentioned';

  test('随包的提示词与 schema 和 lab/model-contract 逐字一致（改了来源要重新运行 tools/gen_person_network_assets.py）', () {
    String read(String f) => File('../../../lab/model-contract/$f').readAsStringSync();
    expect(dayNotesPrompt, read('day_notes_v2.prompt.md'));
    expect(dayNotesSchema, jsonDecode(read('day_notes_v2.schema.json')));
    expect(pairStoryPrompt, read('pair_story_v2.prompt.md'));
    expect(pairStorySchema, jsonDecode(read('pair_story_v2.schema.json')));
    expect(personPortraitPrompt, read('person_portrait_v5.prompt.md'));
    expect(personPortraitSchema, jsonDecode(read('person_portrait_v5.schema.json')));
    expect(selfPortraitPrompt, read('self_portrait_v3.prompt.md'));
    expect(selfPortraitSchema, jsonDecode(read('self_portrait_v3.schema.json')));
    expect(portraitProofPrompt, read('portrait_proof_v2.prompt.md'));
    expect(portraitProofSchema, jsonDecode(read('portrait_proof_v2.schema.json')));
    expect(selfChatPrompt, read('self_chat_v1.prompt.md'));
    expect(selfChatSchema, jsonDecode(read('self_chat_v1.schema.json')));
  });

  test('人物档案：确认过的人按确认先后编号，带用户自己的资料、和你的关系（有向的分清谁是谁）、标的与日记里看出来的关系、"不是人"的写法', () async {
    await s.x("UPDATE people SET met_on='2020-09-01', note='住在老家' WHERE id='pc'");
    await s.x("INSERT INTO person_aliases (id,person_id,alias,alias_norm,scope,source,created_utc_ms) VALUES ('a1','pa','张哥','张哥','global','user',1)");
    await s.x("INSERT INTO person_fields (id,person_id,label,value,position,created_utc_ms) VALUES ('f1','pa','关系','大学同学',0,1), "
        "('f2','pa','性别','男',1,1), ('f3','pa','生日','3月5日',2,1), ('f4','pb','备用','',0,1)");
    await s.x("INSERT INTO person_tags (id,person_id,tag,created_utc_ms) VALUES ('t1','pa','靠谱',1)");
    await s.x("INSERT INTO person_notes (id,person_id,text,created_utc_ms) VALUES ('n1','pa','大学室友',1)");
    await s.x("INSERT INTO user_relations (relation_key,a_person_id,b_person_id,kind,directed,period,state,created_utc_ms) VALUES "
        "('u1','pb','me','teacher_student',1,'current','active',1), ('u2','me','pd','superior_subordinate',1,'current','active',2), "
        "('u3','pa','pc','friend',0,'past','active',3), ('u4','pa','pd','friend',0,'current','revoked',4)");
    await tell('pb|pd', '球友');
    await tell('pa|pb', ''); // 看不出关系的不写
    await s.x("INSERT INTO rejection_rules (id,kind,rule_key,rejected_utc_ms) VALUES ('x1','not_a_person','他妈',1)");
    final a = await readArchive(s);
    expect(a.text, '人物档案（用户确认过的人；"和你"等资料是用户自己填的，只作参考）：\n'
        'P1 小张｜也叫：张哥｜和你：大学同学｜性别：男｜生日：3月5日｜你的标签：靠谱\n'
        'P2 老王｜和你：老师\n'
        'P3 妈妈｜认识于：2020-09-01｜备注：住在老家\n'
        'P4 小李｜和你：你是 TA 的上级\n'
        'P5 张同学\n'
        '已知的人与人关系：\n'
        '- P1 与 P3：以前的朋友（你标的）\n'
        '- P2 与 P4：球友（日记里看出来的）\n'
        '用户说过"不是人"的写法：他妈');
    expect(a.selfId, 'me');
    expect(a.byKey['P4']!.id, 'pd');
    await s.x("UPDATE people SET merged_into='pa' WHERE id='pa2'");
    await s.x("UPDATE people SET archived_utc_ms=1 WHERE id='pc'");
    expect([for (final x in (await readArchive(s)).people) x.line.split('｜').first], ['P1 小张', 'P2 老王', 'P3 小李']);
  });

  group('每天读一遍，记一本账', () {
    test('输入：人物档案（带圈子）、别的日子的大事、所有有字的卡（没认出人的也进，只有图片的不进）；涉及两个别人的事另拆一条给"他们之间"；内容不变不重读', () async {
      await peopleCommands(s).createGroup('球队', personIds: ['pa', 'pb']);
      final c0 = await card('去年借给小李两万，一直没还。', {'pd': m}, at: DateTime.utc(2026, 11, 20, 4).millisecondsSinceEpoch);
      fake.replies.add(day([ev('c1', ['我'], ['P4'], '你去年借给小李两万，小李一直没还', '借给小李两万', weight: 4, on: '2025')]));
      expect(await runner.runNext(), JobRunResult.done);
      final c1 = await card('今天算了一晚上的账。', {});
      final c2 = await card('和小张、老王一起吃火锅，老王请客，我挺过意不去的。', {'pa': p, 'pb': p}, minute: 2), d = await date(c2);
      await s.x("UPDATE cards SET content='' WHERE id=?", [await card('图', {}, minute: 5)]);
      fake.replies.add(day([
        ev('c2', ['P2'], ['P1', '我'], '老王请 P1 和我吃火锅', '老王请客', weight: 3, think: '我觉得下次该我请', feel: [
          {'word': '过意不去', 'said': true, 'quote': '我挺过意不去的'}, {'word': '开心', 'said': false, 'quote': '不在原文里'}]),
        ev('c1', ['我'], [], '我算了一晚上的账', '算了一晚上的账', kind: 'habit', weight: 9),
      ]));
      expect(await runner.runNext(), JobRunResult.done);
      final msg = fake.calls.last.single['content'] as String;
      expect(msg, startsWith('人物档案（用户确认过的人；"和你"等资料是用户自己填的，只作参考）：\nP1 小张｜圈子：球队\nP2 老王｜圈子：球队\nP3 妈妈\nP4 小李\nP5 张同学\n'));
      expect(msg, endsWith('不要抄进这一天）：\n- 2026-11-20 你去年借给小李两万，小李一直没还\n\n日期：$d（周六）\n卡片：\n[c1] 09:00\n今天算了一晚上的账。\n'
          '[c2] 09:02\n和小张、老王一起吃火锅，老王请客，我挺过意不去的。'));
      expect((await notes()).skip(1), [
        {'card_id': c2, 'about': 'event', 'a_person_id': null, 'b_person_id': null, 'kind': 'happen', 'text': '老王请 小张 和你吃火锅', 'how': '', 'quote': '老王请客', 'with_json': '["pb","pa"]', 'weight': 3, 'revoked_utc_ms': null},
        {'card_id': c1, 'about': 'event', 'a_person_id': null, 'b_person_id': null, 'kind': 'habit', 'text': '你算了一晚上的账', 'how': '', 'quote': '算了一晚上的账', 'with_json': '[]', 'weight': 5, 'revoked_utc_ms': null},
        {'card_id': c2, 'about': 'pair', 'a_person_id': 'pb', 'b_person_id': 'pa', 'kind': '', 'text': '老王请 小张 和你吃火锅', 'how': 'event', 'quote': '老王请客', 'with_json': '[]', 'weight': 2, 'revoked_utc_ms': null},
      ]);
      final e = (await readLedger(s, person: 'pa')).single;
      expect([e.cardId, e.date, e.who, e.to, e.think, e.feel, e.mine, e.heavy], [c2, d, ['pb'], ['pa', ledgerMe], '你觉得下次该你请', [(word: '过意不去', said: true, quote: '我挺过意不去的')], true, false]);
      expect(ledgerLine('f01', e, await ledgerNames(s)), '[f01] $d 分量3 亲历｜老王 → 小张、你｜老王请 小张 和你吃火锅｜你怎么想：你觉得下次该你请｜你的感受：过意不去｜原话：「老王请客」');
      expect([for (final x in await readHeavy(s, '2026-11-20')) x.cardId], [c0]);
      expect((await s.q('SELECT dirty_utc_ms, model, prompt_version, dropped_json FROM relation_days WHERE logical_date=?', [d])).single,
          {'dirty_utc_ms': null, 'model': 'fake-model', 'prompt_version': 'day_notes_v2', 'dropped_json': '[]'});
      expect(await runner.runNext(), isNull);
      await markNoteDayDirty(s, d);
      expect(await runner.runNext(), isNull); // 指纹没变：不重读
      expect(fake.calls, hasLength(2));
    });

    test('那一天还有没认完人的卡：先等；认完再排', () async {
      final c = await card('小张和老王吵架了。', {'pa': p, 'pb': m});
      final w = await cards.writeCard('晚上见了小李。'); // 还要认人
      expect(await runner.runNext(), isNull);
      expect([fake.calls, await noteDaysLeft(s)], [isEmpty, 1]);
      await markObserved(s, w);
      fake.replies.add(day([ev('c1', ['P1'], ['P2'], '小张和老王吵了一架', '小张和老王吵架')]));
      expect(await runner.runNext(), JobRunResult.done);
      expect([(await notes()).first['card_id'], await noteDaysLeft(s)], [c, 0]);
    });

    test('重读：内容相同的留原 id，其余整批替换；划掉过的那张卡、那一对换个说法也不写回（合并后的人也算同一对）', () async {
      final c = await card('小张和老王一起打球，妈妈夸小张。', {'pa': p, 'pb': p, 'pc': m});
      fake.replies.add(day([ev('c1', ['P1'], ['P2'], '小张和老王打球', '一起打球'), ev('c1', ['P3'], ['P1'], '妈妈夸小张', '妈妈夸小张')]));
      await runner.runNext();
      Future<List<Row>> pairs() => s.q("SELECT id, text, revoked_utc_ms IS NOT NULL AS gone FROM notes WHERE about='pair' ORDER BY rowid");
      final before = (await pairs()).first['id'];
      await strikePair(s, 'pc', 'pa');
      await s.x("UPDATE people SET merged_into='pa' WHERE id='pa2'");
      await cards.editCard(c, '小张和老王一起打球，妈妈夸小张，老王说小张球技好。', expectedRevision: 1);
      await markObserved(s, c, revision: 2);
      await s.x('UPDATE card_people SET card_revision=2 WHERE card_id=?', [c]);
      fake.replies.add(day([
        ev('c1', ['P1'], ['P2'], '小张和老王打球', '一起打球'),
        ev('c1', ['P1'], ['P3'], '妈妈很喜欢小张', '妈妈夸小张'),
        ev('c1', ['P2'], ['P1'], '老王夸小张球技好', '老王说小张球技好', kind: 'said'),
      ]));
      expect(await runner.runNext(), JobRunResult.done);
      expect([for (final r in await pairs()) '${r['text']}:${r['gone']}'], ['小张和老王打球:0', '妈妈夸小张:1', '老王夸小张球技好:0']);
      expect((await pairs()).first['id'], before);
      expect([for (final e in await readLedger(s)) e.text], ['小张和老王打球', '妈妈很喜欢小张', '老王夸小张球技好'], reason: '划掉的是关系，那件事还在账上');
    });

    test('那一天不再有有字的卡：删掉记下的，记成空；漏标的日子全面核对时补上', () async {
      final c = await card('一个人打球。', {}), d = await date(c);
      fake.replies.add(day([ev('c1', ['我'], [], '你一个人打了球', '一个人打球')]));
      await runner.runNext();
      await cards.deleteCard(c);
      expect(await runner.runNext(), isNull);
      expect([await notes(), (await s.q('SELECT done_hash FROM relation_days WHERE logical_date=?', [d])).single['done_hash']], [isEmpty, emptyNotesHash]);
      await card('又写了一张。', {});
      await s.x('DELETE FROM relation_days');
      expect(await catchUpNoteDays(s), 1);
      expect((await s.q('SELECT dirty_utc_ms FROM relation_days WHERE logical_date=?', [d])).single['dirty_utc_ms'], isNotNull);
    });

    test('结构不对返修一次；仍不对按失败退避。旧版排着的任务指纹对不上，自己取消', () async {
      final d = await date(await card('小张和老王一起打球。', {'pa': p, 'pb': p}));
      await s.x("INSERT INTO processing_jobs (id,kind,subject_id,idempotency_key,state,stage,created_utc_ms) VALUES ('old','day_relations',?,'k','queued','旧指纹',0)", [d]);
      fake.replies.addAll([(error: null, raw: {'evidence': []}), (error: null, raw: [])]);
      expect(await runner.runNext(), JobRunResult.retry);
      expect(fake.calls, hasLength(2));
      expect(fake.calls.last.last['content'], contains('顶层应是 {"events"'));
      expect((await s.q("SELECT state FROM processing_jobs WHERE id='old'")).single['state'], 'cancelled');
    });

    test('说得很重的话附近一条都没记：再问一次；第二次反而更差就用第一次的；丢掉的和原因留着能查', () async {
      const heavy = '中午吃了面。后来又想起工作室那件事，我气得一宿没睡，越想越气，他一直瞒着我。';
      await card('${'今天天气不错，出门走了走。' * 20}$heavy', {});
      fake.replies.addAll([
        day([ev('c1', ['我'], [], '你出门走了走', '今天天气不错，出门走了走'), ev('c1', ['我'], [], '你一直在走', '今天天气不错'), ev('c1', [], [], '', '')]),
        day([]),
      ]);
      expect(await runner.runNext(), JobRunResult.done);
      expect(fake.calls.last.last['content'], allOf(contains('附近的事一条都没记'), contains('气得一宿没睡'), contains('第 3 条的 what 是空的')));
      expect([for (final e in await readLedger(s)) e.text], ['你出门走了走', '你一直在走']);
      expect((await s.q('SELECT dropped_json FROM relation_days')).single['dropped_json'], allOf(contains('没写是什么事'), contains('附近的事一条都没记')));
    });

    test('校验：编号写成"P1 小张"也认，称呼照写；这一天没说到的人不算；原话抄错换成最像的一句，卡片写错用原文找；只涉及一个人时"他 / 她"按性别写对；刷到的、固定关系封顶', () async {
      await s.x("INSERT INTO person_fields (id,person_id,label,value,position,created_utc_ms) VALUES ('f1','pc','性别','女',0,1)");
      final c1 = await card('小张和老王一起打球，妈妈打电话来，说他腰疼又犯了。保安不让停车。', {'pa': p, 'pb': p});
      await card('晚上和小李吃饭，刷到一个讲存钱的。', {'pd': p}, minute: 5);
      final input = (await readNotesInput(s, await date(c1)))!, archive = await readArchive(s, include: input.people);
      final r = checkNotes({'events': [
        ev('c1', ['P1 小张', 'P5'], ['P2（老王）'], '小张和老王打球', '一起 打球', weight: null),
        ev('c1', ['P3'], ['我'], '妈妈说他腰疼又犯了，让我“我儿子早点回来”', '妈妈说她腰疼犯了', teller: '妈妈', on: '2026-12-30', known: '听说'), // 原话抄错；日期在以后
        ev('c1', ['保安'], ['我'], '保安不让你停车', '保安不让停车', on: '2026-11'),
        ev('c1', ['P2', 'P9'], ['P1'], '老王是小张的教练', '一起打球', kind: 'relation', weight: 5),
        ev('c1', ['P1'], ['我'], '小张是你同学', '一起打球', kind: 'relation'), // 固定关系只记两个别人之间的
        ev('c9', ['我'], ['P4'], '你和小李吃了饭', '晚上和小李吃饭'), // 卡片编号写错，原文唯一对上
        ev('c2', ['我'], [], '刷到讲存钱的', '刷到一个讲存钱的', known: '刷到', weight: 5),
        ev('c1', [], [], '你梦到老王走了', '一起打球', known: '做梦', weight: 5),
        ev('c2', ['我'], [], '完全对不上的内容', '不在原文里'),
        'x',
      ]}, input, archive);
      expect(r.structural, isEmpty);
      expect(r.gaps, ['「小张和老王打球」没有写 weight']);
      // 一条里塞了几件不同时候的重事：让它拆开；轻的不管
      List<String> split(int weight) => checkNotes({'events': [{...ev('c1', ['P1'], ['我'], '小张回得慢，又想起暑假那次', '一起打球', weight: weight), 'when': '今天；暑假；上周六'}]}, input, archive).gaps;
      expect([split(4).single, split(3)], [contains('几件不同时候的事（今天；暑假；上周六）'), isEmpty]);
      final events = [for (final n in r.notes) if (n.about == 'event') n];
      expect([for (final n in events) '${n.cardId == c1 ? 'c1' : 'c2'}|${(n.detail['who'] as List).join(',')}→${(n.detail['to'] as List).join(',')}|${n.weight}|${n.text}'], [
        'c1|pa→pb|2|小张和老王打球', // 张同学（P5）今天没出现
        'c1|pc→me|2|妈妈说她腰疼又犯了，让你“我儿子早点回来”',
        'c1|保安→me|2|保安不让你停车',
        'c1|pb→pa|2|老王是小张的教练',
        'c2|me→pd|2|你和小李吃了饭',
        'c2|me→|2|刷到讲存钱的',
        'c1|me→|3|你梦到老王走了',
      ]);
      expect(events.last.people, ['pb'], reason: '正文里写到名字就算和 TA 有关');
      expect([events[1].quote, events[1].detail['teller'], events[1].detail['on'], events[2].detail['on']], ['小张和老王一起打球，妈妈打电话来，说他腰疼又犯了。', '妈妈', null, '2026-11']);
      expect([for (final n in r.notes) if (n.about == 'pair') '${n.a}-${n.b}|${n.how}'], ['pa-pb|event', 'pb-pa|said']);
      expect(r.dropped, hasLength(4));
      expect(checkNotes({'events': []}, input, archive).structural, isEmpty, reason: '写得少，没什么可记');
    });
  });

  group('每一对的来龙去脉', () {
    /// 小张和老王在同一个圈子，老王请小张吃过饭；小李是老王介绍的。
    Future<void> read() async {
      await peopleCommands(s).createGroup('球队', personIds: ['pa', 'pb'], bond: '球友');
      await s.x("INSERT INTO person_fields (id,person_id,label,value,position,created_utc_ms) VALUES ('f1','pa','关系','大学同学',0,1), ('f2','pa','性别','男',1,1)");
      await card('老王请小张吃火锅。', {'pa': p, 'pb': p}, minute: 1);
      await card('老王介绍小李给我认识。', {'pb': p, 'pd': m}, minute: 2);
      fake.replies.add(day([ev('c1', ['P2'], ['P1'], '老王请小张吃火锅', '老王请小张吃火锅'), ev('c2', ['P2'], ['P4', '我'], '老王介绍小李给你认识', '老王介绍小李')]));
      expect(await runner.runNext(), JobRunResult.done);
    }

    test('读完一天按对写：输入有两人、圈子的叫法、你标的说法、全部条目；第二次带上次写的说法；指纹不变不重写，圈子变了只重写那一对', () async {
      await read();
      final ids = await noteIds();
      storyFake.replies.addAll([story('球友，请过客', how: 'event', now: '走得近', tone: 'good', story: '老王请小张吃过火锅（b1）。'), story('介绍人', ids: ['b1（介绍）', 'b9'])]);
      await drain();
      expect([for (final c in storyFake.calls) c.single['content']], [
        '两个人：\n- 小张｜和"我"：大学同学｜男｜圈子：球队\n- 老王｜圈子：球队\n已经知道的：\n- 两人同在圈子「球队」，那里的人互相是：球友\n条目：\n'
            '[b1] 2026-11-28 老王请小张吃火锅｜原文：「老王请小张吃火锅。」',
        '两个人：\n- 老王｜圈子：球队\n- 小李\n已经知道的：无\n条目：\n[b1] 2026-11-28 老王介绍小李给你认识｜原文：「老王介绍小李给我认识。」',
      ]);
      final t = await told();
      expect([for (final c in const ['label', 'how', 'now', 'tone', 'story', 'note_ids_json', 'model', 'prompt_version']) t['pa|pb']![c]],
          ['球友，请过客', 'event', '走得近', 'good', '老王请小张吃过火锅。', jsonEncode([ids['老王请小张吃火锅']]), 'story-model', 'pair_story_v2']);
      expect(jsonDecode(t['pb|pd']!['note_ids_json'] as String), [ids['老王介绍小李给你认识']]);
      expect(await stories.runNext(), isNull);
      storyFake.always = story('球友');
      await peopleCommands(s).editGroup((await readGroups(s)).single.id, bond: '队友');
      await peopleCommands(s).setPairLabel('pb', 'pa', '老搭档');
      await drain();
      expect(storyFake.calls, hasLength(3));
      expect(storyFake.calls.last.single['content'], contains('那里的人互相是：队友\n- "我"标的说法：小张 与 老王：老搭档\n- 上一次写的说法：球友，请过客\n条目：'));
    });

    test('原文给原话所在的整句和后一句；没有句号的一长段只给原话', () async {
      final c1 = await card('先去买了漆。小张在下面扶梯子，扶了二十分钟。大家都看出来了，就他俩不知道。后来下雨了。', {'pa': p, 'pb': p});
      final c2 = await card('${'前' * 90}小张和老王吵架${'后' * 90}', {'pa': p, 'pb': p}, minute: 1);
      for (final (id, c, q) in [('n1', c1, '小张在下面扶梯子'), ('n2', c2, '小张和老王吵架')]) {
        await s.x("INSERT INTO notes (id,logical_date,card_id,about,a_person_id,b_person_id,text,how,quote,created_utc_ms) VALUES (?,'2026-11-28',?,'pair','pa','pb','事',  'event',?,1)", [id, c, q]);
      }
      expect((await readStoryInputs(s))['pa|pb']!.items, ['[b1] 2026-11-28 事｜原文：「小张在下面扶梯子，扶了二十分钟。大家都看出来了，就他俩不知道。」', '[b2] 2026-11-28 事｜原文：「小张和老王吵架」']);
    });

    test('原文带上"他们""他"的指代标注，带着标注也对得上原话在哪', () async {
      final c = await card('小张说老王欠他钱。晚上他俩吵起来了，小李把他们都赶出去了。', {'pa': p, 'pb': m, 'pd': p});
      for (final (i, (at, name)) in const [(6, '小张'), (11, '小张、老王'), (21, '小张、老王')].indexed) {
        await s.x("INSERT INTO card_pronouns (card_id, ordinal, card_revision, at, written, person_id, name) VALUES (?,?,1,?,'他',?,?)", [c, i, at, i == 0 ? 'pa' : null, i == 0 ? '' : name]);
      }
      await s.x("INSERT INTO notes (id,logical_date,card_id,about,a_person_id,b_person_id,text,how,quote,created_utc_ms) VALUES ('n1','2026-11-28',?,'pair','pa','pb','小张和老王吵架','event','他俩吵起来了',1)", [c]);
      expect((await readStoryInputs(s))['pa|pb']!.items.single, endsWith('｜原文：「晚上他俩〔小张、老王〕吵起来了，小李把他们〔小张、老王〕都赶出去了。」'));
    });

    test('记录都没了：那一段删掉；还有日子在读时先不排', () async {
      await read();
      storyFake.always = story('认识');
      await drain();
      await s.x("UPDATE notes SET revoked_utc_ms=1 WHERE text='老王请小张吃火锅'");
      await s.x("INSERT INTO processing_jobs (id,kind,subject_id,idempotency_key,state,stage,created_utc_ms) "
          "VALUES ('j1','day_relations','2026-11-29','day_relations:2026-11-29','queued','x',1)");
      expect(await enqueuePairStories(s), 0);
      expect((await told()).keys, contains('pa|pb'));
      await s.x("DELETE FROM processing_jobs WHERE id='j1'");
      await enqueuePairStories(s);
      expect((await told()).keys, ['pb|pd']);
    });

    test('依据对不上、说法太长、枚举不对：返修一次，仍不对按失败退避；看不出关系（空）存下来但不画', () async {
      await read();
      storyFake.replies.addAll([story('请过客', ids: ['b7']), story('这个说法实在是太长太长了啊啊', how: 'x', tone: 'y'), story('', story: '', ids: [])]);
      expect(await stories.runNext(), JobRunResult.retry);
      expect(storyFake.calls.last.last['content'], contains('ids 里没有一个是输入里的条目编号'));
      expect(await stories.runNext(), JobRunResult.done);
      expect((await told())['pb|pd']!['label'], '');
      expect((await net()).between('pb', 'pd'), isNull);
    });
  });

  group('关系网', () {
    test('一对人一个说法：你标的 → 日记里写的 → 圈子的叫法 → 常一起；四样都带着；合并的人归到一起；只是一起被提到不算', () async {
      final c1 = await card('和小张、老王吃饭。', {'pa': p, 'pb': p, 'me': p}, at: DateTime.utc(2026, 11, 20, 4).millisecondsSinceEpoch);
      await card('妈妈说小张很懂事。', {'pc': m, 'pa2': m});
      final c3 = await card('老王介绍小李给我认识。', {'pb': p, 'pd': m});
      for (var i = 0; i < oftenTogether; i++) {
        await card('妈妈和小李聊天。', {'pc': p, 'pd': p}, minute: 10 + i);
      }
      await s.x("UPDATE people SET merged_into='pa' WHERE id='pa2'");
      await note('n1', c3, 'pb', 'pd');
      await note('n2', c1, 'pa2', 'pb');
      await tell('pb|pd', '老王介绍的', how: 'sense', ids: ['n1', 'gone']);
      await tell('pa2|pb', '欠着饭', now: '还没请', tone: 'mixed', ids: ['n2']); // 张同学合并进了小张
      await tell('pa|pc', '');
      final groups = peopleCommands(s);
      await groups.createGroup('家', personIds: ['pa', 'pb', 'pd'], bond: '家人');
      await groups.createGroup('没说叫什么', personIds: ['pa', 'pc']);
      var x = await net();
      expect(x.names.keys, unorderedEquals(['pa', 'pb', 'pc', 'pd']));
      expect([for (final l in x.links) '${l.id}:${l.label}:${l.line.name}'],
          ['pa|pb:欠着饭:solid', 'pa|pd:家人:solid', 'pb|pd:介绍的:dashed', 'pc|pd:常一起:faint']);
      final l = x.between('pb', 'pa')!;
      expect([l.told, l.now, l.tone, l.story, l.bond, l.circle, l.cards, l.last, l.together], ['欠着饭', '还没请', 'mixed', '来龙去脉', '家人', '家', [c1], '2026-11-20', 1]);
      expect([for (final l in x.linksOf('pd')) l.other('pd')], ['pa', 'pb', 'pc']);
      expect([x.metrics('pa')!.neighbors, x.metrics('pc')!.neighbors], [{'pb', 'pd'}, {'pd'}]); // 小张和妈妈只是一起被提到
      expect([x.metrics('pa')!.cards, x.metrics('pa')!.first, x.cooccur[pairOf('pa', 'pc')]!.length], [2, '2026-11-20', 1]); // 合并进来的"张同学"那张也算
      // 你标了说法：线上写你的，来龙去脉还在；清空就去掉，都能撤销
      final undo = await groups.setPairLabel('pb', 'pa', ' 老同学 ');
      x = await net();
      expect([x.between('pa', 'pb')!.label, x.between('pa', 'pb')!.mine, x.between('pa', 'pb')!.story], ['老同学', '老同学', '来龙去脉']);
      final cleared = await groups.setPairLabel('pa', 'pb', '');
      expect((await net()).between('pa', 'pb')!.label, '欠着饭');
      await undoCommands(s).undo(cleared);
      expect((await net()).between('pa', 'pb')!.label, '老同学');
      await undoCommands(s).undo(undo);
      expect((await net()).between('pa', 'pb')!.mine, '');
      await expectLater(groups.setPairLabel('pa', 'me', '朋友'), throwsA(isA<CommandRejected>()));
      await expectLater(groups.setPairLabel('pa', 'pb', '长' * (maxPairLabel + 1)), throwsA(isA<CommandRejected>()));
    });

    test('"不对，划掉"：两人之间记下的事全部划掉、来龙去脉删掉；撤回后原样恢复', () async {
      final c = await card('老王介绍小李给我认识，说小张也来。', {'pb': p, 'pd': m, 'pa': m});
      await note('n1', c, 'pb', 'pd');
      await note('n2', c, 'pd', 'pb', text: '认识');
      await note('n3', c, 'pb', 'pa');
      await tell('pb|pd', '老王介绍的', ids: ['n1', 'n2']);
      final before = await told();
      expect([for (final n in await readPairNotes(s, 'pd', 'pb')) '${n.id}:${n.date}:${n.quote}'], ['n1:2026-11-28:原话', 'n2:2026-11-28:原话']);
      final struck = await strikePair(s, 'pd', 'pb');
      expect([for (final r in await s.q('SELECT id FROM notes WHERE revoked_utc_ms IS NOT NULL ORDER BY id')) r['id']], ['n1', 'n2']);
      expect([await told(), await readPairNotes(s, 'pd', 'pb')], [isEmpty, isEmpty]);
      await undoStrikePair(s, struck);
      expect(await s.q('SELECT id FROM notes WHERE revoked_utc_ms IS NOT NULL'), isEmpty);
      expect(await told(), before);
    });

    test('圈子：改名、改叫法都带着另一列和成员，能撤销；第一次按"和你的关系"分好，已在圈子里的、只有一个人的不列', () async {
      final c = peopleCommands(s);
      await c.createGroup('旧圈', personIds: ['pa2'], bond: '同学');
      await c.renameGroup((await readGroups(s)).single.id, '新圈');
      expect([for (final g in await readCircles(s)) '${g.name}/${g.bond}/${g.members}'], ['新圈/同学/{pa2}']);
      final undo = await c.editGroup((await readGroups(s)).single.id, bond: '');
      expect((await readCircles(s)).single.bond, '');
      await undoCommands(s).undo(undo);
      expect((await readCircles(s)).single.bond, '同学');
      await s.x("INSERT INTO person_fields (id,person_id,label,value,position,created_utc_ms) VALUES ('f1','pa','关系','师弟',0,1), ('f2','pb','关系','导师',0,1), "
          "('f3','pc','关系','妈妈',0,1), ('f4','pa2','关系','同门',0,1), ('f5','pd','关系','房东',0,1)");
      expect([for (final d in await suggestCircles(s)) '${d.name}/${d.bond}/${d.members}'], ['实验室/同门/[pa, pb]']);
      // 圈子没写"互相是什么"的不算分好；"对象的导师"说的是别人的关系
      await c.editGroup((await readGroups(s)).single.id, bond: '');
      await s.x("UPDATE person_fields SET value='对象（小李）的导师' WHERE id='f2'");
      expect([for (final d in await suggestCircles(s)) '${d.name}/${d.members}'], ['实验室/[pa, pa2]']);
    });
  });
}
