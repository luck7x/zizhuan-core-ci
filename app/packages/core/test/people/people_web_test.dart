// 主动把人和人连起来（people_web.dart）：资料里写到别人的、推得出来的都连上；日记里写出说法的以日记为准；划掉的不再连；资料变了马上重连，只是日记多了隔一阵再连。全部虚构。
import 'dart:convert';
import 'dart:io';

import 'package:drift/native.dart';
import 'package:test/test.dart';
import 'package:timezone/data/latest.dart' as tzdata;
import 'package:zizhuan_core/assembly/assembly.dart';
import 'package:zizhuan_core/base/src/clock.dart';
import 'package:zizhuan_core/base/src/ids.dart';
import 'package:zizhuan_core/infra/src/ai/model_call.dart';
import 'package:zizhuan_core/infra/src/db/database.dart';
import 'package:zizhuan_core/infra/src/db/store.dart';
import 'package:zizhuan_core/infra/src/jobs/job_queue.dart';
import 'package:zizhuan_core/people/src/ai/person_network_assets.dart';
import 'package:zizhuan_core/people/src/network/pair_edit.dart';
import 'package:zizhuan_core/people/src/network/people_web.dart';
import 'package:zizhuan_core/people/src/network/person_network.dart';
import 'package:zizhuan_core/people/src/network/story_runner.dart';

import '../support/fake_task_model.dart';

Map<String, Object?> link(String a, String b, String label, {String how = 'sense', String why = '看得出来', List<String> from = const ['资料']}) =>
    {'a': a, 'b': b, 'label': label, 'how': how, 'why': why, 'from': from};
ModelReply web(List<Object?> links) => (error: null, raw: {'links': links});

void main() {
  setUpAll(tzdata.initializeTimeZones);
  late AppDb db;
  late Store s;
  late FakeClock clock;
  late FakeTaskModel fake, storyFake;
  late PairStoryRunner runner;

  setUp(() async {
    db = assembledDb(NativeDatabase.memory());
    clock = FakeClock(DateTime.utc(2026, 11, 28, 4).millisecondsSinceEpoch);
    s = assembledStore(db, clock, newId: sequentialIds('r'));
    fake = FakeTaskModel('web-model');
    storyFake = FakeTaskModel('story-model');
    runner = PairStoryRunner(s, storyFake, web: fake);
    // P1 苏雨（对象）、P2 王宁（对象的导师）、P3 妈妈、P4 爸爸、P5 周默
    await s.x("INSERT INTO people (id, display_name, palette_id, is_self, confirmed_utc_ms) VALUES ('me','我',0,1,1), ('pa','苏雨',1,0,1), ('pb','王宁',2,0,2), ('pc','妈妈',3,0,3), ('pd','爸爸',4,0,4), ('pe','周默',5,0,5)");
    await s.x("INSERT INTO person_fields (id,person_id,label,value,position,created_utc_ms) VALUES ('f1','pa','关系','对象',0,1), ('f2','pb','关系','对象（苏雨）的导师',0,1), ('f3','pc','关系','妈妈',0,1), ('f4','pd','关系','爸爸',0,1)");
  });
  tearDown(() => db.close());

  Future<void> event(String id, String text, List<String> who, {String date = '2026-11-28'}) async {
    final c = await cardCommands(s).writeCard(text, autoAnalyze: false);
    await s.x("INSERT INTO notes (id,logical_date,card_id,about,kind,text,quote,with_json,weight,detail_json,created_utc_ms) VALUES (?,?,?,'event','happen',?,?,?,2,?,1)",
        [id, date, c, text, text, jsonEncode(who), jsonEncode({'who': who, 'to': <String>[], 'known': '亲历'})]);
    await s.x('DELETE FROM relation_days'); // 日子算读完了
    await s.x('DELETE FROM pronoun_days');
  }

  Future<Map<String, (String, PairLine, String)>> lines() async => {for (final l in (await readNetwork(s, today: '2026-11-28')).links) if (l.web) l.id: (l.label, l.line, l.story)};

  test('提示词与 schema 和 lab/model-contract 一致', () {
    String read(String f) => File('../../../lab/model-contract/$f').readAsStringSync();
    expect([peopleWebPrompt, peopleWebSchema], [read('people_web_v1.prompt.md'), jsonDecode(read('people_web_v1.schema.json'))]);
  });

  test('输入：全部人的资料、已经知道的、写到他们的账；核对：不认识的、没依据的、写了人名的、依据里没有这两个人的不要；资料里写到却没连的列出来', () async {
    await event('n1', '王宁给苏雨布置了任务，苏雨很紧张', ['pa', 'pb']);
    await event('n2', '你去跑步了', ['me']);
    await event('n3', '婚礼上苏雨坐在周默旁边，没去坐妈妈旁边', ['pa', 'pe', 'pc']);
    await s.x("INSERT INTO user_relations (relation_key,a_person_id,b_person_id,kind,directed,period,label,state,created_utc_ms) VALUES ('u1','pa','pe','other',0,'current','同学','active',1)");
    final x = (await readWebInput(s))!;
    expect(x.message, allOf(contains('P2 王宁｜和你：对象（苏雨）的导师'), contains('- P1 与 P5：同学'), contains('[e1] 2026-11-28 王宁给苏雨布置了任务'), isNot(contains('跑步'))));
    final r = checkWeb(web([
      link('P2', 'P1 苏雨', '导师和学生', how: 'said', why: '王宁（P2）是苏雨的导师，还给她布置过任务（e1）。', from: ['资料', 'e1']),
      link('P3', 'P4', '夫妻', how: 'said'), // 没有哪份资料写到对方：算推出来的
      link('P1', 'P5', '同学'), // 你标过了
      link('P1', 'P9', '朋友'),
      link('P3', 'P5', '邻居', from: ['e1']), // 那件事里没有这两个人
      link('P1', 'P3', '苏雨的婆婆'),
      link('P4', 'P5', '同事', from: []),
      link('P2', 'P5', '同实验室'), // 只是同在一处
      link('P3', 'P5', '朋友', how: 'event', from: ['e2']), // 不在同一小句里：那件事不是他们俩之间的
      link('P2', 'P3', '朋友', why: '都认识你，但两人之间看不出什么关系。'),
    ]).raw, x);
    expect([for (final l in r.links!) [l.a, l.b, l.label, l.how, l.why, l.from]], [['pa', 'pb', '导师和学生', 'said', '王宁是苏雨的导师，还给她布置过任务。', ['n1']], ['pc', 'pd', '夫妻', 'sense', '看得出来', <String>[]]]);
    expect(r.wants, isEmpty);
    expect(checkWeb(web([]).raw, x).wants.single, allOf(contains('P1 苏雨'), contains('P2 王宁')));
    expect(checkWeb('x', x).structural, isNotEmpty);
  });

  test('连上：明说的实线、推出来的虚线；漏了资料里写明的返修一次；没变化不再请求；资料变了马上重连，只是多了日记隔 20 小时', () async {
    await event('n1', '王宁给苏雨布置了任务', ['pa', 'pb']);
    final both = [link('P1', 'P2', '导师和学生', why: '你在王宁的资料里写过。'), link('P3', 'P4', '夫妻', why: '一个是你妈，一个是你爸。')];
    fake.replies.addAll([web([both.last]), web(both)]);
    expect(await runner.runNext(), JobRunResult.done);
    expect(fake.calls.last.last['content'], contains('却没有连上：P1 苏雨 和 P2 王宁'));
    expect(await lines(), {'pa|pb': ('导师和学生', PairLine.solid, '你在王宁的资料里写过。'), 'pc|pd': ('夫妻', PairLine.dashed, '一个是你妈，一个是你爸。')});
    expect(await runner.runNext(), isNull);
    await event('n2', '周默和爸爸下了一盘棋', ['pe', 'pd']);
    expect(await runner.runNext(), isNull, reason: '只是多了日记，先不急');
    clock.ms += webEvery.inMilliseconds;
    fake.replies.add(web([...both, link('P4', 'P5', '棋友', how: 'event', from: ['e2'])]));
    expect(await runner.runNext(), JobRunResult.done);
    expect((await lines()).keys, ['pa|pb', 'pc|pd', 'pd|pe']);
    await s.x("INSERT INTO person_fields (id,person_id,label,value,position,created_utc_ms) VALUES ('f5','pe','关系','爸爸的徒弟',0,1)");
    fake.replies.add(web([both.first, link('P4', 'P5', '师徒')]));
    expect(await runner.runNext(), JobRunResult.done);
    expect((await lines())['pd|pe'], ('师徒', PairLine.solid, '看得出来'), reason: '换上新的一批');
  });

  test('日记里写出说法的以日记为准；划掉的不再连，撤回就回来', () async {
    fake.replies.add(web([link('P1', 'P2', '导师和学生'), link('P3', 'P4', '夫妻')]));
    expect(await runner.runNext(), JobRunResult.done);
    final undo = await strikePair(s, 'pd', 'pc');
    expect([undo.web, (await lines()).keys.toList()], ['pc|pd', ['pa|pb']]);
    fake.replies.add(web([link('P1', 'P2', '导师和学生'), link('P3', 'P4', '夫妻')]));
    expect(await runner.runNext(), JobRunResult.done, reason: '划掉的变了，重连一次');
    expect(fake.calls.last.single['content'], contains('用户说不对的（不要再写）：\n- P3 与 P4'));
    expect((await lines()).keys, ['pa|pb']);
    await undoStrikePair(s, undo);
    expect((await lines()).keys, ['pa|pb', 'pc|pd']);
    // 日记里他们俩的事：看不出说法时留着连上的，写得出就换成日记的
    final c = await cardCommands(s).writeCard('王宁和苏雨。', autoAnalyze: false);
    await s.x("INSERT INTO notes (id,logical_date,card_id,about,a_person_id,b_person_id,text,how,quote,created_utc_ms) VALUES ('q1','2026-11-28',?,'pair','pa','pb','一起开会','event','原话',1)", [c]);
    await s.x('DELETE FROM relation_days');
    await s.x('DELETE FROM pronoun_days');
    storyFake.replies.add((error: null, raw: {'label': '', 'how': 'sense', 'now': '', 'tone': 'plain', 'story': '', 'ids': <String>[]}));
    expect(await runner.runNext(), JobRunResult.done);
    expect((await lines())['pa|pb']!.$1, '导师和学生');
    await s.x("UPDATE pair_stories SET source_hash='旧' WHERE pair_key='pa|pb'");
    storyFake.replies.add((error: null, raw: {'label': '师生', 'how': 'said', 'now': '', 'tone': 'plain', 'story': '王宁带苏雨。', 'ids': ['b1']}));
    expect(await runner.runNext(), JobRunResult.done);
    expect(await lines(), {'pc|pd': ('夫妻', PairLine.dashed, '看得出来')});
    expect((await readNetwork(s, today: '2026-11-28')).between('pa', 'pb')!.label, '师生');
  });
}
