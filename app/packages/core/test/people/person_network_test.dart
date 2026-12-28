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
import 'package:zizhuan_core/people/src/ai/person_network_model.dart' show portraitProofSchema;
import 'package:zizhuan_core/people/src/ai/person_network_assets.dart';
import 'package:zizhuan_core/people/src/commands/person_profiles.dart' show readGroups;
import 'package:zizhuan_core/people/src/knowledge/archive.dart';
import 'package:zizhuan_core/people/src/network/person_network.dart';
import 'package:zizhuan_core/people/src/network/circles.dart';
import 'package:zizhuan_core/people/src/network/notes_check.dart';
import 'package:zizhuan_core/people/src/network/notes_input.dart';
import 'package:zizhuan_core/people/src/network/notes_jobs.dart';
import 'package:zizhuan_core/people/src/network/notes_runner.dart';
import 'package:zizhuan_core/people/src/network/pair_edit.dart';
import 'package:zizhuan_core/people/src/network/story_input.dart';
import 'package:zizhuan_core/people/src/network/story_runner.dart';

import '../support/fake_task_model.dart';
import '../support/people_source.dart' show markObserved;

Map<String, Object?> bt(String card, String a, String b, String what, String quote, {String relation = '', String basis = 'event', String tone = 'plain'}) =>
    {'card': card, 'a': a, 'b': b, 'relation': relation, 'what': what, 'basis': basis, 'tone': tone, 'quote': quote};

Map<String, Object?> my(String card, String text, String quote, {String kind = 'doing', List<String> who = const []}) =>
    {'card': card, 'kind': kind, 'text': text, 'with': who, 'quote': quote};

ModelReply day({List<Object?> between = const [], List<Object?> me = const []}) => (error: null, raw: {'between': between, 'me': me});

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
  Future<List<Row>> notes() => s.q('SELECT card_id, about, a_person_id, b_person_id, kind, label, text, how, tone, quote, with_json, revoked_utc_ms FROM notes ORDER BY rowid');
  Future<Map<String, String>> noteIds() async => {for (final r in await s.q('SELECT id, text FROM notes')) r['text'] as String: r['id'] as String};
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
    expect(dayNotesPrompt, read('day_notes_v1.prompt.md'));
    expect(dayNotesSchema, jsonDecode(read('day_notes_v1.schema.json')));
    expect(pairStoryPrompt, read('pair_story_v1.prompt.md'));
    expect(pairStorySchema, jsonDecode(read('pair_story_v1.schema.json')));
    expect(personPortraitPrompt, read('person_portrait_v3.prompt.md'));
    expect(personPortraitSchema, jsonDecode(read('person_portrait_v3.schema.json')));
    expect(selfPortraitPrompt, read('self_portrait_v1.prompt.md'));
    expect(selfPortraitSchema, jsonDecode(read('self_portrait_v1.schema.json')));
    expect(portraitProofPrompt, read('portrait_proof_v1.prompt.md'));
    // 校对的结构：前面加 issues，去掉写的时候的草稿，别的照原样
    expect(portraitProofSchema(personPortraitSchema)['required'], ['issues', ...(personPortraitSchema['required'] as List).skip(2)]);
    expect((portraitProofSchema(selfPortraitSchema)['properties'] as Map).keys, ['issues', ...(selfPortraitSchema['properties'] as Map).keys]);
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

  group('每天读一遍', () {
    test('输入：人物档案（带圈子）+ 所有有字的卡（没认出人的也进，只有图片的不进）；他们之间、关于"我"的都写进去；内容不变不重读', () async {
      await peopleCommands(s).createGroup('球队', personIds: ['pa', 'pb']);
      final c1 = await card('今天算了一晚上的账。', {});
      final c2 = await card('和小张、老王一起吃火锅，老王请客。', {'pa': p, 'pb': p}, minute: 2), d = await date(c2);
      await s.x("UPDATE cards SET content='' WHERE id=?", [await card('图', {}, minute: 5)]);
      fake.replies.add(day(
        between: [bt('c2', 'P2', 'P1', '老王（P2）请小张吃火锅', '老王请客', relation: '球友', tone: 'good')],
        me: [my('c1', '你算了一晚上的账', '算了一晚上的账', kind: 'care'), my('c2', '你和小张、老王吃了火锅', '一起吃火锅', kind: 'toward', who: ['P1', 'P9'])],
      ));
      expect(await runner.runNext(), JobRunResult.done);
      final msg = fake.calls.single.single['content'] as String;
      expect(msg, startsWith('人物档案（用户确认过的人；"和你"等资料是用户自己填的，只作参考）：\nP1 小张｜圈子：球队\nP2 老王｜圈子：球队\nP3 妈妈\nP4 小李\nP5 张同学\n'));
      expect(msg, endsWith('\n\n日期：$d\n卡片：\n[c1] 09:00\n今天算了一晚上的账。\n'
          '[c2] 09:02（写了名字的人：P1 小张（在场）、P2 老王（在场））\n和小张、老王一起吃火锅，老王请客。'));
      const me = {'about': 'me', 'a_person_id': null, 'b_person_id': null, 'label': '', 'how': '', 'tone': 'plain', 'revoked_utc_ms': null};
      expect(await notes(), [
        {'card_id': c2, 'about': 'pair', 'a_person_id': 'pb', 'b_person_id': 'pa', 'kind': '', 'label': '球友', 'text': '老王请小张吃火锅', 'how': 'event', 'tone': 'good',
          'quote': '老王请客', 'with_json': '[]', 'revoked_utc_ms': null},
        {...me, 'card_id': c1, 'kind': 'care', 'text': '你算了一晚上的账', 'quote': '算了一晚上的账', 'with_json': '[]'},
        {...me, 'card_id': c2, 'kind': 'toward', 'text': '你和小张、老王吃了火锅', 'quote': '一起吃火锅', 'with_json': '["pa"]'},
      ]);
      expect((await s.q('SELECT dirty_utc_ms, model, prompt_version FROM relation_days WHERE logical_date=?', [d])).single,
          {'dirty_utc_ms': null, 'model': 'fake-model', 'prompt_version': 'day_notes_v1'});
      expect(await runner.runNext(), isNull);
      await markNoteDayDirty(s, d);
      expect(await runner.runNext(), isNull); // 指纹没变：不重读
      expect(fake.calls, hasLength(1));
    });

    test('那一天还有没认完人的卡：先等；认完再排', () async {
      final c = await card('小张和老王吵架了。', {'pa': p, 'pb': m});
      final w = await cards.writeCard('晚上见了小李。'); // 还要认人
      expect(await runner.runNext(), isNull);
      expect([fake.calls, await noteDaysLeft(s)], [isEmpty, 1]);
      await markObserved(s, w);
      fake.replies.add(day(between: [bt('c1', 'P1', 'P2', '小张和老王吵了一架', '小张和老王吵架', tone: 'bad')]));
      expect(await runner.runNext(), JobRunResult.done);
      expect([(await notes()).single['card_id'], await noteDaysLeft(s)], [c, 0]);
    });

    test('重读：内容相同的留原 id，其余整批替换；划掉过的那张卡、那一对换个说法也不写回（合并后的人也算同一对）', () async {
      final c = await card('小张和老王一起打球，妈妈夸小张。', {'pa': p, 'pb': p, 'pc': m});
      fake.replies.add(day(between: [bt('c1', 'P1', 'P2', '小张和老王打球', '一起打球'), bt('c1', 'P3', 'P1', '妈妈夸小张', '妈妈夸小张')]));
      await runner.runNext();
      final before = await noteIds();
      await strikePair(s, 'pc', 'pa');
      await s.x("UPDATE people SET merged_into='pa' WHERE id='pa2'");
      await cards.editCard(c, '小张和老王一起打球，妈妈夸小张，老王说小张球技好。', expectedRevision: 1);
      await markObserved(s, c, revision: 2);
      await s.x('UPDATE card_people SET card_revision=2 WHERE card_id=?', [c]);
      fake.replies.add(day(between: [
        bt('c1', 'P1', 'P2', '小张和老王打球', '一起打球'),
        bt('c1', 'P1', 'P3', '妈妈很喜欢小张', '妈妈夸小张'),
        bt('c1', 'P2', 'P1', '老王夸小张球技好', '老王说小张球技好', relation: '球友', basis: 'said'),
      ]));
      expect(await runner.runNext(), JobRunResult.done);
      expect([for (final r in await notes()) '${r['text']}:${r['revoked_utc_ms'] != null}'], ['小张和老王打球:false', '妈妈夸小张:true', '老王夸小张球技好:false']);
      expect((await noteIds())['小张和老王打球'], before['小张和老王打球']);
    });

    test('那一天不再有有字的卡：删掉记下的，记成空；漏标的日子全面核对时补上', () async {
      final c = await card('一个人打球。', {}), d = await date(c);
      fake.replies.add(day(me: [my('c1', '你一个人打了球', '一个人打球')]));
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
      expect(fake.calls.last.last['content'], contains('顶层应是 {"between"'));
      expect((await s.q("SELECT state FROM processing_jobs WHERE id='old'")).single['state'], 'cancelled');
    });

    test('校验：编号写成"P1 小张"也认；card 漏了或写错时用原文唯一对上；两端不是档案里的人、有"我"、当天没有着落、两端相同、原文对不上、枚举不对的丢掉；"我"的最多 6 条', () async {
      final c1 = await card('小张和老王一起打球，妈妈打电话来。', {'pa': p, 'pb': p});
      final c2 = await card('晚上和小李吃饭。', {'pd': p}, minute: 5);
      final input = (await readNotesInput(s, await date(c1)))!, archive = await readArchive(s, include: input.people);
      final r = checkNotes({
        'between': [
          bt('c1', 'P1 小张', 'P2（老王）', '小张和老王（c1）打球', '一起 打球', relation: '这是一个特别特别长的关系词啊'),
          bt('c1', 'P2', 'P1', '小张和老王打球', '一起打球'), // 同卡同一对、同一句：重复
          bt('c9', 'P3', 'P1', '妈妈给小张打电话', '妈妈打电话来'), // 卡片编号写错，原文唯一对上；妈妈是原文里的名字
          bt('c1', 'P1', 'P9', '不认识的人', '一起打球'),
          bt('c1', 'ME', 'P1', '和我', '一起打球'),
          bt('c1', 'P1', 'P1', '自己', '一起打球'),
          bt('c1', 'P1', 'P2', '去爬山了', '去爬山'),
          bt('c1', 'P1', 'P2', '猜的', '一起打球', basis: 'guess'),
          bt('c1', 'P5', 'P1', '张同学今天没出现', '一起打球'),
          bt('c2', 'P3', 'P1', '两端都在别的卡里', '和小李吃饭'),
          bt('c2', 'P4', 'P1', '小李说了小张的事', '和小李吃饭'), // 小张在当天另一张卡里
          'x',
        ],
        'me': [
          my('c2', '你和小李吃了饭', '和小李吃饭', who: ['P4 小李', 'ME']),
          my('c2', '没有这种类别', '和小李吃饭', kind: 'mood'),
          for (var i = 0; i < 9; i++) my('c2', '第 $i 条', '和小李吃饭'),
        ],
      }, input, archive);
      expect(r.structural, isEmpty);
      expect([for (final l in r.notes.where((l) => l.about == 'pair')) '${l.cardId == c1 ? 'c1' : '?'}|${l.a}-${l.b}|${l.label}|${l.text}'],
          ['c1|pa-pb||小张和老王打球', 'c1|pc-pa||妈妈给小张打电话', '?|pd-pa||小李说了小张的事']);
      final me = [for (final l in r.notes.where((l) => l.about == 'me')) l];
      expect([me.length, me.first.cardId, me.first.people], [maxMeNotes, c2, ['pd']]);
      expect(checkNotes({'between': []}, input, archive).structural, isNotEmpty);
    });
  });

  group('每一对的来龙去脉', () {
    /// 小张和老王在同一个圈子，老王请小张吃过饭；小李是老王介绍的。
    Future<void> read() async {
      await peopleCommands(s).createGroup('球队', personIds: ['pa', 'pb'], bond: '球友');
      await s.x("INSERT INTO person_fields (id,person_id,label,value,position,created_utc_ms) VALUES ('f1','pa','关系','大学同学',0,1), ('f2','pa','性别','男',1,1)");
      await card('老王请小张吃火锅。', {'pa': p, 'pb': p}, minute: 1);
      await card('老王介绍小李给我认识。', {'pb': p, 'pd': m}, minute: 2);
      fake.replies.add(day(between: [bt('c1', 'P2', 'P1', '老王请小张吃火锅', '老王请小张吃火锅', tone: 'good'), bt('c2', 'P2', 'P4', '老王介绍小李给你认识', '老王介绍小李', relation: '熟人')]));
      expect(await runner.runNext(), JobRunResult.done);
    }

    test('读完一天按对写：输入有两人、圈子的叫法、你标的说法、全部条目；第二次带上次写的说法；指纹不变不重写，圈子变了只重写那一对', () async {
      await read();
      final ids = await noteIds();
      storyFake.replies.addAll([story('球友，请过客', how: 'event', now: '走得近', tone: 'good', story: '老王请小张吃过火锅（b1）。'), story('老王介绍的', ids: ['b1（介绍）', 'b9'])]);
      await drain();
      expect([for (final c in storyFake.calls) c.single['content']], [
        '两个人：\n- 小张｜和"我"：大学同学｜男｜圈子：球队\n- 老王｜圈子：球队\n已经知道的：\n- 两人同在圈子「球队」，那里的人互相是：球友\n条目：\n'
            '[b1] 2026-11-28 老王请小张吃火锅｜原文：「老王请小张吃火锅。」',
        '两个人：\n- 老王｜圈子：球队\n- 小李\n已经知道的：无\n条目：\n[b1] 2026-11-28 老王介绍小李给你认识（关系：熟人）｜原文：「老王介绍小李给我认识。」',
      ]);
      final t = await told();
      expect([for (final c in const ['label', 'how', 'now', 'tone', 'story', 'note_ids_json', 'model', 'prompt_version']) t['pa|pb']![c]],
          ['球友，请过客', 'event', '走得近', 'good', '老王请小张吃过火锅。', jsonEncode([ids['老王请小张吃火锅']]), 'story-model', 'pair_story_v1']);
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

    test('"他俩"先认清指谁：两端不在里面、原话里也没点名的丢掉；认清了的两个人都只写在前一张卡里也算有着落', () async {
      final c1 = await card('小张说老王欠他钱。', {'pa': p, 'pb': m});
      await card('晚上他俩吵起来了，小李把两个人都赶出去了。', {'pd': p}, minute: 5);
      final input = (await readNotesInput(s, await date(c1)))!, archive = await readArchive(s, include: input.people);
      expect(input.userMessage(archive), contains('[c2] 09:05（写了名字的人：P4 小李（在场）；前一张卡说到：P1 小张、P2 老王）\n'));
      List<Map<String, Object?>> notes() => [bt('c2', 'P1', 'P2', '小张和老王吵架', '他俩吵起来了'), bt('c2', 'P4', 'P2', '小李和老王吵架', '晚上他俩吵起来了'), bt('c2', 'P4', 'P1', '小李把小张赶出去', '小李把两个人都赶出去了')];
      final who = [{'card': 'c2', 'words': '他俩', 'why': '前一张在说', 'people': ['P1', 'P2']}, {'card': 'c2', 'words': '两个人', 'why': '同上', 'people': ['P1', 'P2']}];
      List<String> kept(Object? w) => [for (final n in checkNotes({'who': w, 'between': notes(), 'me': []}, input, archive).notes) n.text];
      expect(kept(who), ['小张和老王吵架', '小李把小张赶出去']);
      // 认清的结果存下来，写来龙去脉时标在原文里
      fake.replies.add((error: null, raw: {'who': who, 'between': notes().sublist(2), 'me': []}));
      expect(await runner.runNext(), JobRunResult.done);
      expect((await readStoryInputs(s))['pa|pd']!.items.single, endsWith('｜原文：「晚上他俩〔小张、老王〕吵起来了，小李把两个人〔小张、老王〕都赶出去了。」'));
      expect(kept([]), ['小李和老王吵架', '小李把小张赶出去'], reason: '没说清"他俩"是谁：两个人都不在这张卡里的没有着落');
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
          ['pa|pb:欠着饭:solid', 'pa|pd:家人:solid', 'pb|pd:老王介绍的:dashed', 'pc|pd:常一起:faint']);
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
    });
  });
}
