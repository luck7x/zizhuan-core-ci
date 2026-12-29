// 人物这一轮（docs/person-views-plan.md）：他 / 她（代码认哪些字、模型片段对位置、加标注、写错判断）；一天的"他 / 她和资料线索"
// （输入、核对、执行者发布、资料线索成为建议、关系证据等它、卡片详情与下游的标注、确认面板的线索）；默认资料（性别、关系只有一个值）；
// 和 AI 聊聊 TA（记一轮、删几轮、去掉一条、清除上下文，都能撤销；压缩摘要；一句话的完整流程）；画像用你在聊天里说的当依据。全部虚构。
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
import 'package:zizhuan_core/infra/src/db/settings_kv.dart';
import 'package:zizhuan_core/infra/src/db/store.dart';
import 'package:zizhuan_core/people/src/ai/person_network_assets.dart';
import 'package:zizhuan_core/people/src/chat/chat_session.dart';
import 'package:zizhuan_core/people/src/chat/person_chat.dart';
import 'package:zizhuan_core/people/src/commands/people.dart';
import 'package:zizhuan_core/infra/src/ai/envelope.dart' show ProviderErrorKind;
import 'package:zizhuan_core/people/src/domain/pronouns.dart';
import 'package:zizhuan_core/people/src/knowledge/upgrade.dart';
import 'package:zizhuan_core/people/src/network/person_network.dart';
import 'package:zizhuan_core/people/src/network/notes_input.dart';
import 'package:zizhuan_core/people/src/network/notes_jobs.dart';
import 'package:zizhuan_core/people/src/portrait/portrait_check.dart';
import 'package:zizhuan_core/people/src/portrait/portrait_input.dart';
import 'package:zizhuan_core/people/src/proof/card_fixes.dart';
import 'package:zizhuan_core/people/src/proof/respell.dart' show nameProofSinceSetting;
import 'package:zizhuan_core/people/src/pronouns/pronoun_answers.dart';
import 'package:zizhuan_core/people/src/pronouns/pronoun_check.dart';
import 'package:zizhuan_core/people/src/pronouns/pronoun_input.dart';
import 'package:zizhuan_core/people/src/pronouns/pronoun_jobs.dart';
import 'package:zizhuan_core/people/src/pronouns/pronoun_read.dart';

import '../support/fake_task_model.dart';
import '../support/people_source.dart' show extraction, markObserved, mention, person, publishSource;

ModelReply reply(Object raw) => (error: null, raw: raw);

void main() {
  setUpAll(tzdata.initializeTimeZones);

  group('他 / 她（纯函数）', () {
    test('认指人的他 / 她、他们、他俩：不算其他、吉他、"关心他人"、口头禅"他妈"；"他妈妈""他人很好"算；连续编号，标注放在"他们"后面', () {
      const t = '其他人弹吉他，他们关心他人，他俩走了，他妈的，他妈妈来了，她笑了，他人其实很好';
      expect([for (final at in pronounOffsets(t)) t.substring(at, at + 2)], ['他们', '他俩', '他妈', '她笑', '他人']);
      expect(numberPronouns('他说他们会来', 3).text, '他<3>说他们<4>会来');
      expect(annotatePronouns('他说他们会来', {0: '林晓', 2: '苏雨、周默'}), '他〔林晓〕说他们〔苏雨、周默〕会来');
      expect(stripPronounNotes('他〔林晓〕说他们〔苏雨、周默〕会来'), '他说他们会来');
      expect([pronounMismatch('她', '男'), pronounMismatch('他', '女'), pronounMismatch('他', '男'), pronounMismatch('她', '')], [true, true, false, false]);
    });
  });

  test('随包的提示词与 schema 和 lab/model-contract 逐字一致（改了来源要重新运行 tools/gen_person_network_assets.py）', () {
    String read(String f) => File('../../../lab/model-contract/$f').readAsStringSync();
    for (final (prompt, schema, name) in [
      (dayPronounsPrompt, dayPronounsSchema, 'day_pronouns_v3'),
      (personChatPrompt, personChatSchema, 'person_chat_v1'),
      (personChatCompactPrompt, personChatCompactSchema, 'person_chat_compact_v1'),
      (personPortraitPrompt, personPortraitSchema, 'person_portrait_v5'),
    ]) {
      expect(prompt, read('$name.prompt.md'), reason: name);
      expect(schema, jsonDecode(read('$name.schema.json')), reason: name);
    }
  });

  late AppDb db;
  late Store s;
  late FakeClock clock;
  late CardCommands cards;
  late PeopleCommands people;
  var n = 0;

  setUp(() async {
    db = assembledDb(NativeDatabase.memory());
    clock = FakeClock(DateTime.utc(2026, 11, 28, 1, 30).millisecondsSinceEpoch); // 上海 09:30
    s = assembledStore(db, clock, newId: sequentialIds('v'));
    cards = cardCommands(s);
    people = peopleCommands(s);
    // 档案编号按确认先后：P1 林晓（男）、P2 苏雨（女）、P3 小葵（没填性别）
    await s.x("INSERT INTO people (id, display_name, palette_id, is_self, confirmed_utc_ms) VALUES ('me','我',0,1,1), ('pa','林晓',1,0,1), "
        "('pb','苏雨',2,0,2), ('pc','小葵',3,0,3)");
    await s.x("INSERT INTO person_fields (id,person_id,label,value,position,created_utc_ms) VALUES ('g1','pa','性别','男',0,1), ('g2','pb','性别','女',0,1), "
        "('r2','pb','关系','对象',1,1)");
    n = 0;
  });
  tearDown(() => db.close());

  /// 写一张已经认过人的卡：[who] 写法 → 人物 id（null = 待确认的新人物）。
  Future<String> card(String text, Map<String, String?> who, {int minute = 0}) async {
    final c = await cards.writeCard(text, autoAnalyze: false, inputUtcMs: DateTime.utc(2026, 11, 28, 1, minute).millisecondsSinceEpoch);
    await markObserved(s, c);
    for (final MapEntry(:key, :value) in who.entries) {
      await s.x("INSERT INTO card_people (id,card_id,card_revision,observation_id,segment,person_id,pending_key,role,surface,source) "
          "VALUES (?,?,1,'obs',0,?,?,'participant',?,'ai')", ['m${++n}', c, value, value == null ? 'k$n' : null, key]);
    }
    return c;
  }

  /// 同上，但走真的认人来源（要改正文的测试用：换了版本人物还在）。
  Future<String> said(String text, Map<String, String> who, {int minute = 0}) async {
    final c = await cards.writeCard(text, inputUtcMs: DateTime.utc(2026, 11, 28, 1, minute).millisecondsSinceEpoch);
    await publishSource(s, c, extraction(text, [for (final MapEntry(:key, :value) in who.entries) person(value, key, '', value)],
        [for (final _ in text.split('\n')) [for (final id in who.values) mention(id, 'participant')]]));
    return c;
  }

  Future<String> date(String c) async => (await s.q('SELECT record_date FROM cards WHERE id=?', [c])).single['record_date'] as String;

  /// 模型的回答：[who] 按编号从 1 开始写指谁（null = 漏了这一号）。
  Map<String, Object?> who(List<String?> who, {List<Object?> profile = const []}) =>
      {'talk': [{'from': 1, 'to': 1, 'about': '说话的是林晓'}], 'who': [for (final (i, r) in who.indexed) if (r != null) {'n': i + 1, 'ref': r}], 'profile': profile};

  group('一天的"他 / 她和资料线索"', () {
    test('输入：整天的代词从头到尾连着编号；核对：编号、名字、新人物、称呼、几个人、不是人、说不清、漏了的都分得清；资料线索要有称谓撑着', () async {
      final c1 = await card('早上和林晓、苏雨去图书馆，林晓在旁边笑，她说他们别吵了。', {'林晓': 'pa', '苏雨': 'pb'}, minute: 1);
      final c2 = await card('下午表姐小禾来看我，他说橘子是外婆家种的。我爸打电话，他催我回家。AI 排的表，他排错了。他来了。', {'小禾': null}, minute: 2);
      await card('今天没见到谁。', {}, minute: 3);
      final input = (await readPronounInput(s, await date(c1)))!;
      expect([for (final c in input.cards) c.id], [c1, c2]);
      final msg = input.userMessage();
      expect(msg, allOf(contains('P1 林晓｜性别：男'), contains('TA<1>说TA们<2>别吵了'), contains('来看我，TA<3>说'), contains('这张卡里认出的人：小禾（新人物）'), endsWith('一共 6 个编号。')));
      final r = checkDayPronouns(who(['P1', 'P1、苏雨', '小禾', '我爸', 'x', null], profile: [
        {'name': '苏雨', 'field': 'gender', 'value': 'female', 'quote': '苏雨'}, // 已经填了：不再记
        {'name': '小禾', 'field': 'gender', 'value': 'female', 'quote': '表姐小禾'},
        {'name': '小禾', 'field': 'to_me', 'value': '表姐', 'quote': '表姐小禾'},
        {'name': '小禾', 'field': 'gender', 'value': 'female', 'quote': '他<3>说橘子是外婆家种的'.replaceAll('外婆', '')}, // 没有称谓、也不在原文里
        {'name': '林晓', 'field': 'to_me', 'value': '图书馆', 'quote': '在旁边笑，TA<1>说'}, // 依据里的 TA 对得上原文（值不在依据里，不记）
      ]), input);
      expect([r.structural, r.missing], [isEmpty, [6]]);
      expect([for (final x in r.pronouns[c1]!) (x.personId, x.name)], [('pa', ''), (null, '林晓、苏雨')]);
      expect(r.pronouns[c1]!.first.note, '说话的是林晓');
      expect([for (final x in r.pronouns[c2]!) (x.personId, x.name)], [(null, '小禾'), (null, '我爸'), (null, pronounNobody), (null, pronounUnsure)]);
      expect(r.profile[c2], [(surface: '小禾', field: 'gender', value: '女', quote: '表姐小禾'), (surface: '小禾', field: 'to_me', value: '表姐', quote: '表姐小禾')]);
      expect(r.profile[c1], isEmpty);
      // 名字代替编号也认；不在原文里的人、说不准的记成不确定；补来的和原来的合在一起
      final more = checkDayPronouns({'who': [{'n': 6, 'ref': '林晓'}]}, input, had: who(['P1', '谁也不是的人', '?']));
      expect([for (final x in [...more.pronouns[c1]!, ...more.pronouns[c2]!]) x.personId ?? x.name], ['pa', '?', '?', '?', '?', 'pa']);
      expect(checkDayPronouns({'x': 1}, input).structural, isNotEmpty);
    });

    test('和同一句里写着的名字自相矛盾：不会是同一个人，再问一次，还这样就是不确定；说 TA 自己的家人、东西不算', () async {
      bool clash(String t, {String ch = '他'}) => pronounClash(t, t.indexOf(ch), const ['林晓', '晓晓']);
      expect([for (final t in const ['林晓师姐问他去不去。', '林晓就知道去找他的时候会这样。', '后来晓晓会跟他说。', '他为什么要坐林晓旁边？']) clash(t)], everyElement(isTrue));
      expect([for (final t in const ['林晓说他累了。', '林晓给他妈打电话。', '林晓把他的包拿走了。', '他说他叫林晓。', '林晓让我跟他说。', '林晓来了，问他也不说。']) clash(t)], everyElement(isFalse));
      final c = await card('林晓问他去不去。他俩不熟。', {'林晓': 'pa', '苏雨': 'pb'}, minute: 1), input = (await readPronounInput(s, await date(c)))!;
      final r = checkDayPronouns(who(['P1', 'P1、林晓']), input);
      expect([r.clash, for (final x in r.pronouns[c]!) x.name], [{1: '林晓', 2: '林晓、林晓'}, '?', '?']);
      expect(checkDayPronouns(who(['P2', 'P1、P2']), input).clash, isEmpty);
      expect([for (final t in const ['他也觉得林晓会去。', '要么不是他买，是林晓买的。']) clash(t)], everyElement(isTrue));
    });

    test('"他们"只写了一个人的再问；"林晓他们"写林晓也行', () async {
      final c = await card('他们都来了。林晓他们也来了。', {'林晓': 'pa', '苏雨': 'pb'}, minute: 1), input = (await readPronounInput(s, await date(c)))!;
      expect([checkDayPronouns(who(['P1', 'P1']), input).single, checkDayPronouns(who(['P1、P2', 'P1']), input).single], [{1: '林晓'}, isEmpty]);
    });

    test('说一个人几乎都写"她"，零星一处写"他"：照原来的字再认一遍，性别和字对得上才换；连着一串的不看', () async {
      await s.x("INSERT INTO people (id, display_name, palette_id, confirmed_utc_ms) VALUES ('pm','周默',5,9)");
      await s.x("INSERT INTO person_fields (id,person_id,label,value,position,created_utc_ms) VALUES ('gm','pm','性别','男',0,1)");
      final c = await card('${'她笑了。' * 3}周默说行，他真好。${'她笑了。' * 7}他说他不想他来。她走了。', {'苏雨': 'pb', '周默': 'pm'}, minute: 1), input = (await readPronounInput(s, await date(c)))!;
      expect([input.userMessage().contains('性别：男'), input.userMessage(asWritten: true).contains('性别'), input.userMessage(asWritten: true).contains('他<4>真好')], [true, false, true]);
      Map<String, Object?> all(String ref) => who(List.filled(15, ref));
      final one = all('P2'), boss = [for (final p in input.archive.people) if (p.id == 'pm') p.key].single;
      expect(oddSpots(input, checkDayPronouns(one, input).pronouns), [4], reason: '后面连着三处，是那一段都转错了');
      Object? at(Object? second, int n) => checkDayPronouns(takeSecond(one, second, [4], input), input).pronouns[c]![n - 1].personId;
      expect([at(all(boss), 4), at(all(boss), 5)], ['pm', 'pb'], reason: '只换那一处');
      expect([at(all('?'), 4), at('坏了', 4)], ['pb', 'pb'], reason: '第二遍说不清、没成，都用第一遍');
      await s.x("UPDATE person_fields SET value='女' WHERE id='gm'");
      final girl = (await readPronounInput(s, await date(c)))!;
      expect(checkDayPronouns(takeSecond(one, all(boss), [4], girl), girl).pronouns[c]![3].personId, 'pb', reason: '周默要是女的，就和"他"对不上');
    });

    test('执行者：等认人做完才排；漏了的号补问一次；写错的字改过来；记账等它做完；资料线索在新人物确认后成为建议；标注给下游', () async {
      final c1 = await said('早上和林晓、苏雨去图书馆，林晓在旁边笑，她说你俩别吵了。', {'林晓': 'pa', '苏雨': 'pb'}, minute: 1);
      final c2 = await card('下午表姐小禾来看我，他说橘子是外婆家种的。', {'小禾': null}, minute: 2);
      final day = await date(c1);
      await markPronounDayDirty(s, day);
      await markNoteDayDirty(s, day);
      expect([await pronounsPending(s, day), await pronounsRunning(s, day)], [true, true]);
      await enqueueDayNotes(s);
      expect(await s.q("SELECT 1 FROM processing_jobs WHERE kind='day_relations'"), isEmpty); // 先等"他 / 她"
      final fake = FakeTaskModel()..replies.addAll([
        reply(who(['P1', null], profile: [{'name': '小禾', 'field': 'gender', 'value': 'female', 'quote': '表姐小禾'}])),
        reply(who([null, '小禾'])),
      ]);
      final runner = dayPronounsRunner(s, fake);
      expect(await runner.runNext(), isNotNull);
      expect(fake.calls.last.last['content'], contains('这几号漏了：2'));
      // 林晓是男的，写成了"她"：正文改过来，人和位置都跟到新版本；不为这个字再请求一次
      expect((await s.q('SELECT content, revision, heard FROM cards WHERE id=?', [c1])).single, {
        'content': '早上和林晓、苏雨去图书馆，林晓在旁边笑，他说你俩别吵了。', 'revision': 2, 'heard': '早上和林晓、苏雨去图书馆，林晓在旁边笑，她说你俩别吵了。'});
      final fix = (await readCardFixes(s, [c1]))[c1]!.single;
      expect((fix.start, fix.heard, fix.written, fix.kind, fix.personId, fix.state), (20, '她', '他', 'pronoun', 'pa', 'applied'));
      expect(await runner.runNext(), isNull); // 内容没变：不再排
      expect([fake.calls.length, await pronounsPending(s, day), await pronounsRunning(s, day)], [2, false, false]);
      expect(await s.q('SELECT card_id, at, written, person_id, name FROM card_pronouns ORDER BY card_id'), [
        {'card_id': c1, 'at': 20, 'written': '他', 'person_id': 'pa', 'name': ''},
        {'card_id': c2, 'at': 10, 'written': '他', 'person_id': null, 'name': '小禾'},
      ]);
      expect((await annotatedCardTexts(s, {c1: '早上和林晓、苏雨去图书馆，林晓在旁边笑，他说你俩别吵了。'}))[c1], contains('他〔林晓〕说'));
      expect((await readNotesInput(s, day))!.cards.first.text, contains('他〔林晓〕')); // 记账的输入带标注，标注变了就重读
      // 确认面板：待确认的新人物在这张卡里的线索
      await s.x("INSERT INTO pending_confirmations (id, kind, dedupe_key, card_id, card_revision, generation, payload_json, state, created_utc_ms) "
          "VALUES ('q1','new_person','person:x',?,1,1,?,'open',1)", [c2, jsonEncode({'alias': '小禾'})]);
      expect(await readPendingProfileHints(s, 'q1'), [(label: '性别', value: '女', quote: '表姐小禾')]);
      // 新人物确认后（这里直接把写法对到人），线索成为建议；已经有待定的、同值被"不用"过的不再建；标注也换成人的名字
      expect(await syncProfileSuggestions(s), 0);
      await s.x("INSERT INTO people (id, display_name, palette_id, confirmed_utc_ms) VALUES ('pd','小禾',4,9)");
      await s.x("UPDATE card_people SET person_id='pd', pending_key=NULL WHERE surface='小禾'");
      expect([await syncProfileSuggestions(s), await syncProfileSuggestions(s)], [1, 0]);
      final sug = (await readFieldSuggestions(s, 'pd')).single;
      expect((sug.label, sug.value, sug.quote), ('性别', '女', '表姐小禾'));
      await people.acceptFieldSuggestion(sug.id);
      final n2 = (await readCardPronouns(s, [c2]))[c2]!.single;
      expect((n2.name, n2.personId, n2.mismatch), ('小禾', 'pd', true)); // 填了"女"，写的是"他"
      // 改了正文：旧标注随版本失效
      await cards.editCard(c2, '下午表姐小禾来看我。', expectedRevision: 1);
      expect(await readCardPronouns(s, [c2]), isEmpty);
    });

    test('写错的"他 / 她"：同一段里有一处认不清就一个字都不改；改回去以后不再改；旧卡片只提议', () async {
      const text = '苏雨来了，他带了橘子。\n苏雨说他累了，他走了。';
      final c = await said(text, {'苏雨': 'pb'}, minute: 1), day = await date(c);
      Future<void> run(List<String> refs) async {
        await markPronounDayDirty(s, day);
        final fake = FakeTaskModel()..replies.add(reply(who(refs)));
        expect(await dayPronounsRunner(s, fake).runNext(), isNotNull);
      }
      Future<List<Object?>> now() async => [
            (await s.q('SELECT content FROM cards WHERE id=?', [c])).single['content'],
            for (final f in (await readCardFixes(s, [c]))[c] ?? const <CardFix>[]) '${f.state} ${f.start} ${f.heard}→${f.written}',
          ];
      await run(['P2', 'P2', '?']);
      expect(await now(), ['苏雨来了，她带了橘子。\n苏雨说他累了，他走了。', 'applied 5 他→她']);
      await proofCommands(s).revert([(await readCardFixes(s, [c]))[c]!.single.id]);
      await run(['P2', '?', 'P2']);
      expect(await now(), [text, 'reverted 5 他→她']);
      expect(await s.q('SELECT person_id FROM card_people WHERE card_id=?', [c]), [{'person_id': 'pb'}], reason: '改的是代词，人没变');

      await s.x('DELETE FROM card_fixes');
      await writeSetting(s, nameProofSinceSetting, '${s.now + 1}');
      await s.x('DELETE FROM pronoun_days');
      await run(['P2', '?', '?']);
      expect(await now(), [text, 'proposed 5 他→她']);
    });

    test('认不清的问你：点了马上算数、那天重新记账；以后重新认也以你说的为准；都不是也记住', () async {
      final c = await card('林晓和苏雨都在。后来他先走了，他忘了伞。她又回来了。', {'林晓': 'pa', '苏雨': 'pb'}), day = await date(c);
      Future<void> run(List<String> refs) async {
        await markPronounDayDirty(s, day);
        await s.x('DELETE FROM pronoun_days');
        await markPronounDayDirty(s, day);
        await dayPronounsRunner(s, FakeTaskModel()..replies.add(reply(who(refs)))).runNext();
      }
      await run(['?', '?', 'P2']);
      final ask = (await readPronounAsks(s, day)).single;
      expect([ask.at.length, ask.before, ask.word, for (final p in ask.people) p.name], [2, '林晓和苏雨都在。后来', '他', '苏雨', '林晓']);
      await s.x('DELETE FROM relation_days');
      await answerPronouns(s, c, ask.at, 'pa');
      expect([for (final x in (await readCardPronouns(s, [c]))[c]!) x.name], ['林晓', '林晓', '苏雨']);
      expect([await readPronounAsks(s, day), (await s.q('SELECT dirty_utc_ms FROM relation_days')).length], [isEmpty, 1]);
      await answerPronouns(s, c, [ask.at.last], null);
      await run(['P2', 'P2', 'P2']);
      expect([for (final x in (await readCardPronouns(s, [c]))[c]!) x.name], ['林晓', '不是认识的人', '苏雨']);
    });

    test('一次性补做：有代词或认出了人的日期标改动；没填性别或关系的人，人物资料建议从头再看', () async {
      final c1 = await card('林晓说他明天来。', {'林晓': 'pa'});
      await s.x("INSERT INTO settings (name, value_json) VALUES ('person_info_seen:pa','[\"card:x\"]'), ('person_info_seen:pb','[\"card:x\"]')");
      await upgradePersonViews(s);
      expect(await s.q('SELECT logical_date FROM pronoun_days WHERE dirty_utc_ms IS NOT NULL'), [{'logical_date': await date(c1)}]);
      // 林晓没填关系：从头再看；苏雨性别、关系都填了：不动
      expect([for (final r in await s.q("SELECT name FROM settings WHERE name GLOB 'person_info_seen:*'")) r['name']], ['person_info_seen:pb']);
      await s.x('DELETE FROM pronoun_days');
      await upgradePersonViews(s);
      expect(await s.q('SELECT * FROM pronoun_days'), isEmpty); // 只做一次
    });
  });

  group('默认资料', () {
    test('性别、关系只有一个值：填新的换掉旧的、清空、性别只收男 / 女；接受 AI 建议也换掉旧值；都能撤销', () async {
      final a = (await people.setFieldValues('pa', '关系', ['同学']))!;
      expect(await people.setFieldValues('pa', '关系', ['同学']), isNull);
      final b = (await people.setFieldValues('pa', '关系', ['表哥']))!;
      Future<List<String>> values(String label) async =>
          [for (final r in await s.q('SELECT value FROM person_fields WHERE person_id=? AND label=? AND revoked_utc_ms IS NULL', ['pa', label])) r['value'] as String];
      expect(await values('关系'), ['表哥']);
      await undoCommands(s).undo(b);
      expect(await values('关系'), ['同学']);
      await undoCommands(s).undo(a);
      expect(await values('关系'), isEmpty);
      await expectLater(people.setFieldValues('pa', '性别', ['不知道']), throwsA(isA<Exception>()));
      await people.setFieldValues('pa', '性别', ['']);
      expect(await values('性别'), isEmpty);
      await s.x("INSERT INTO cards (id, content, input_utc_ms, input_tz, input_offset_min, record_date, day_boundary_min, created_utc_ms, updated_utc_ms) "
          "VALUES ('cx','我哥林晓',1,'Asia/Shanghai',480,'2026-11-28',240,1,1)");
      await s.x("INSERT INTO person_fields (id,person_id,label,value,position,created_utc_ms) VALUES ('old','pa','性别','女',0,1)");
      await s.x("INSERT INTO person_field_suggestions (id,person_id,label,value,card_id,quote,state,created_utc_ms) VALUES ('s1','pa','性别','男','cx','我哥林晓','open',1)");
      final accept = await people.acceptFieldSuggestion('s1');
      expect(await values('性别'), ['男']);
      await undoCommands(s).undo(accept);
      expect(await values('性别'), ['女']);
    });

    test('确认新人物时一起填上点选的性别、关系：同一个命令，撤销一起撤', () async {
      const text = '小禾来了。';
      final c = await cards.writeCard(text);
      await publishSource(s, c, extraction(text, [person('p', '小禾')], [[mention('p')]]));
      final q = (await s.q('SELECT * FROM pending_confirmations WHERE card_id=?', [c])).single;
      final r = await people.confirmPerson(q['id'] as String, const NewPerson(), generation: q['generation'] as int,
          fields: {'性别': '女', '关系': '表姐', '爱好': '跑步'});
      expect(await s.q('SELECT label, value FROM person_fields WHERE person_id=? AND revoked_utc_ms IS NULL ORDER BY position', [r.personId]),
          [{'label': '性别', 'value': '女'}, {'label': '关系', 'value': '表姐'}]);
      await undoCommands(s).undo(r.commandId);
      expect(await s.q('SELECT 1 FROM person_fields WHERE person_id=? AND revoked_utc_ms IS NULL', [r.personId]), isEmpty);
    });
  });

  group('和 AI 聊聊 TA', () {
    late PersonChatCommands chat;
    setUp(() => chat = PersonChatCommands(s));

    test('记一轮（没有对话段就新开）；删几轮连同记下的、去掉一条、清除上下文都能撤销；摘要压进去的轮被删了就作废', () async {
      final t1 = await chat.appendTurn('pa', user: '林晓其实是我表哥', ai: '记下了', model: 'm', notes: ['林晓是我表哥', ' ']);
      clock.advance(const Duration(minutes: 1));
      final t2 = await chat.appendTurn('pa', user: '他最近忙', ai: '嗯', model: 'm');
      final chatId = (await currentChatId(s, 'pa'))!;
      expect([for (final t in await readChatTurns(s, chatId)) (t.user, t.notes.length)], [('林晓其实是我表哥', 1), ('他最近忙', 0)]);
      await chat.saveSummary(chatId, [t1], '摘要', model: 'm');
      expect((await validChatSummary(s, chatId, [t1, t2]))?.text, '摘要');
      final del = await chat.deleteTurns([t1]);
      expect([for (final t in await readChatTurns(s, chatId)) t.id], [t2]);
      expect(await validChatSummary(s, chatId, [t2]), isNull);
      expect(await s.q('SELECT 1 FROM person_chat_notes WHERE revoked_utc_ms IS NULL'), isEmpty);
      await undoCommands(s).undo(del);
      expect((await readChatTurns(s, chatId)).first.notes.single.text, '林晓是我表哥');
      final note = (await readChatTurns(s, chatId)).first.notes.single.id;
      final rm = await chat.removeNote(note);
      expect((await readChatTurns(s, chatId)).first.notes, isEmpty);
      await undoCommands(s).undo(rm);
      clock.advance(const Duration(minutes: 1));
      final clear = (await chat.clearContext('pa'))!;
      expect(await chat.clearContext('pa'), isNull); // 新的一段还是空的
      final now = (await currentChatId(s, 'pa'))!;
      expect(now, isNot(chatId));
      expect([for (final x in await readChatSessions(s, 'pa')) (x.current, x.turns.length)], [(false, 2), (true, 0)]);
      await undoCommands(s).undo(clear);
      expect(await currentChatId(s, 'pa'), chatId);
      await expectLater(chat.appendTurn('ghost', user: 'x', ai: 'y', model: 'm'), throwsA(isA<Exception>()));
    });

    test('一句话：材料带卡片和画像，对话长了先压缩较早的几轮；回答、记下的、资料建议；模型出错什么都不记；关了压缩就不压', () async {
      await card('和林晓吃饭', {'林晓': 'pa'});
      await s.x("INSERT INTO person_portraits (person_id, portrait_json, source_hash, card_ids_json, generated_utc_ms, model, prompt_version) "
          "VALUES ('pa', ?, 'h', '[]', 1, 'm', 'v')", [jsonEncode({'v': 4, 'words': ['吃货'], 'first': {'text': '爱吃饭'}, 'person': [{'title': '常约饭', 'text': '一周约三次'}]})]);
      final long = 'x' * 1100;
      for (var i = 0; i < 8; i++) {
        clock.advance(const Duration(minutes: 1));
        await PersonChatCommands(s).appendTurn('pa', user: '第$i句$long', ai: '回$i$long', model: 'm');
      }
      final talk = FakeTaskModel('chat-model')
        ..replies.add(reply({'reply': '他是你表哥啊', 'remember': ['林晓是我表哥'], 'fields': [
          {'label': '关系', 'value': '表哥'}, {'label': '性别', 'value': '不男不女'},
        ]}));
      final squeeze = FakeTaskModel('chat-model')..replies.add(reply({'summary': '前两句的摘要'}));
      final r = await askPersonChat(s, 'pa', '林晓其实是我表哥', chat: talk, compact: squeeze, tzName: 'Asia/Shanghai');
      expect(r.error, isNull);
      expect(r.reply, '他是你表哥啊');
      expect(r.notes, ['林晓是我表哥']);
      expect(r.fields, [(label: '关系', value: '表哥')]);
      expect(squeeze.calls.single.single['content'], allOf(contains('第0句'), contains('第1句'), isNot(contains('第2句'))));
      final sent = talk.calls.single.single['content'] as String;
      expect(sent, allOf(contains('和林晓吃饭'), contains('几个词：吃货\n爱吃饭\n- 常约饭：一周约三次'), contains('前两句的摘要'), contains('第2句'), isNot(contains('第1句')),
          contains('我刚说：林晓其实是我表哥')));
      final chatId = (await currentChatId(s, 'pa'))!;
      expect((await readChatTurns(s, chatId)).last.notes.single.text, '林晓是我表哥');
      // 模型出错：不记
      final bad = FakeTaskModel()..replies.add((error: ProviderErrorKind.timeout, raw: null));
      final e = await askPersonChat(s, 'pa', '再说一句', chat: bad, tzName: 'Asia/Shanghai');
      expect(e.error, isNotNull);
      expect((await readChatTurns(s, chatId)).length, 9);
      // 关了压缩：不调压缩
      await setChatCompact(s, false);
      final quiet = FakeTaskModel()..replies.add(reply({'reply': '好', 'remember': [], 'fields': []}));
      final noSqueeze = FakeTaskModel();
      await askPersonChat(s, 'pa', '嗯', chat: quiet, compact: noSqueeze, tzName: 'Asia/Shanghai');
      expect(noSqueeze.calls, isEmpty);
    });

    test('画像：你在聊天里说的进输入（u 编号），可以当依据，存成 said；只有你说的也算合格；删掉那一轮就不进了', () async {
      await card('和林晓吃饭', {'林晓': 'pa'});
      final turn = await PersonChatCommands(s).appendTurn('pa', user: '他是我表哥', ai: '好', model: 'm', notes: ['林晓是我表哥']);
      Future<PortraitInput> input() async => (await readPortraitInput(s, 'pa', await readNetwork(s, today: '2026-11-28')))!;
      final x = await input();
      expect(x.message, contains('[u1] 2026-11-28 林晓是我表哥'));
      final checked = checkPortrait({
        'words': <String>[], 'first': {'text': '一家人', 'from': <String>[]}, 'person': [{'title': '自家人', 'text': '林晓是你表哥', 'from': ['u1']}],
      }, x);
      expect((checked.portrait!['person'] as List).single, {'title': '自家人', 'text': '林晓是你表哥', 'cards': <String>[], 'said': [{'text': '林晓是我表哥', 'date': '2026-11-28', 'mine': false}]});
      await PersonChatCommands(s).deleteTurns([turn]);
      final y = await input();
      expect(y.message, isNot(contains('林晓是我表哥')));
      expect(y.hash, isNot(x.hash));
    });
  });
}
