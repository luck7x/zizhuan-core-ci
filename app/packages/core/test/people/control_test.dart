// 关系由你说了算（docs/control-plan.md §1–§3）：关系和资料能写几个；随便选两个人建关系、说过的话、自己写来龙去脉、让 AI 重写；
// 和 AI 聊同路人：听到的马上记上、能撤回、认不出的名字不记、能清空。全部虚构。
import 'package:drift/native.dart';
import 'package:test/test.dart';
import 'package:timezone/data/latest.dart' as tzdata;
import 'package:zizhuan_core/assembly/assembly.dart';
import 'package:zizhuan_core/base/src/clock.dart';
import 'package:zizhuan_core/base/src/ids.dart';
import 'package:zizhuan_core/infra/src/ai/envelope.dart';
import 'package:zizhuan_core/infra/src/commands/command_log.dart';
import 'package:zizhuan_core/infra/src/db/database.dart';
import 'package:zizhuan_core/infra/src/db/store.dart';
import 'package:zizhuan_core/infra/src/jobs/job_queue.dart';
import 'package:zizhuan_core/people/src/chat/people_chat.dart';
import 'package:zizhuan_core/people/src/commands/people.dart';
import 'package:zizhuan_core/people/src/network/pair_edit.dart';
import 'package:zizhuan_core/people/src/network/person_network.dart';
import 'package:zizhuan_core/people/src/network/story_runner.dart';

import '../support/fake_task_model.dart';

const tz = 'Asia/Shanghai';

void main() {
  setUpAll(tzdata.initializeTimeZones);
  late AppDb db;
  late Store s;
  late PeopleCommands people;
  late PairCommands pairs;
  late FakeTaskModel model;

  setUp(() async {
    db = assembledDb(NativeDatabase.memory());
    s = assembledStore(db, FakeClock(DateTime.utc(2026, 11, 28, 1).millisecondsSinceEpoch), newId: sequentialIds('c'));
    people = peopleCommands(s);
    pairs = PairCommands(s);
    model = FakeTaskModel('chat-model');
    await s.x("INSERT INTO people (id, display_name, palette_id, is_self, confirmed_utc_ms) VALUES ('me','我',0,1,1), ('a','林知夏',1,0,1), "
        "('b','周屿',2,0,2), ('c','陈默',3,0,3)");
  });
  tearDown(() => db.close());

  Future<PairLink?> link(String x, String y) async => (await readNetwork(s, today: '2026-11-28')).between(x, y);
  Future<List<String>> values(String id, String label) async => [for (final f in await readPersonFields(s, id)) if (f.label == label) f.value];

  test('关系可以几个，一次换成这几个、能撤销；性别只有一个；别的资料也能写几个', () async {
    final first = await people.setFieldValues('a', relationLabel, ['对象', '同门', '对象', ' ']);
    expect(await values('a', relationLabel), ['对象', '同门']);
    await people.addFieldValue('a', relationLabel, '同事');
    expect(await values('a', relationLabel), ['对象', '同门', '同事']);
    expect(await people.setFieldValues('a', relationLabel, ['对象', '同门', '同事']), isNull, reason: '没有变化');
    await people.setFieldValues('a', '爱好', ['摄影', '羽毛球']);
    expect(await values('a', '爱好'), ['摄影', '羽毛球']);
    await people.setFieldValues('a', genderLabel, ['女']);
    await expectLater(people.setFieldValues('a', genderLabel, ['女', '男']), throwsA(isA<CommandRejected>()));
    expect(await values('a', genderLabel), ['女']);
    expect(first, isNotNull);
    final last = await people.setFieldValues('a', relationLabel, ['同门']);
    await undoCommands(s).undo(last!);
    expect((await values('a', relationLabel)).toSet(), {'对象', '同门', '同事'});
  });

  test('日记里没写过的两个人也能建关系：几个说法、说过的话、自己写的来龙去脉；每一步都能撤销', () async {
    expect(await link('a', 'b'), isNull);
    final command = await pairs.setLabels('b', 'a', ['表亲', '室友']);
    var l = (await link('a', 'b'))!;
    expect(l.labels, ['表亲', '室友']);
    expect(l.label, '表亲、室友');
    await undoCommands(s).undo(command);
    expect(await link('a', 'b'), isNull);

    await pairs.say('a', 'b', '他们是小学同学，后来一起开店。', labels: ['合伙人']);
    l = (await link('b', 'a'))!;
    expect([...l.labels, l.said], ['合伙人', 1]);
    expect((await readPairWords(s)).values.single.says.single.text, '他们是小学同学，后来一起开店。');
    await pairs.setStory('a', 'b', '从小就认识。');
    l = (await link('a', 'b'))!;
    expect([l.story, l.own], ['从小就认识。', true]);
    await pairs.setStory('a', 'b', '');
    expect((await link('a', 'b'))!.own, isFalse, reason: '还给 AI 写');
    await expectLater(pairs.setLabels('a', 'a', ['朋友']), throwsA(isA<CommandRejected>()));
    await expectLater(pairs.setLabels('a', 'me', ['朋友']), throwsA(isA<CommandRejected>()));
    await pairs.clear('a', 'b');
    expect(await link('a', 'b'), isNull);
    expect(await pairs.clear('a', 'b'), isNull);
  });

  test('只有你说过的一对，AI 也写来龙去脉；让它重写就再写一遍；你自己写的它不改', () async {
    await pairs.say('a', 'b', '他们是大学室友。', labels: ['室友']);
    final runner = PairStoryRunner(s, model);
    Object reply(String story) => {'label': '室友', 'how': 'said', 'now': '', 'tone': 'plain', 'story': story, 'ids': <String>[]};
    model.replies.add((error: null, raw: reply('大学时住一起。')));
    expect(await runner.runNext(), JobRunResult.done);
    expect('${model.calls.single}', contains('他们是大学室友。'));
    expect((await link('a', 'b'))!.story, '大学时住一起。');
    expect(await runner.runNext(), isNull);
    await rewritePair(s, 'b', 'a');
    model.replies.add((error: null, raw: reply('大学四年都住一起。')));
    expect(await runner.runNext(), JobRunResult.done);
    expect((await link('a', 'b'))!.story, '大学四年都住一起。');
    await pairs.setStory('a', 'b', '我自己写的。');
    expect((await link('a', 'b'))!.story, '我自己写的。');
  });

  test('和 AI 聊同路人：一句话里的几段关系都记上；认不出的名字、"我"不记；点掉一条就是撤销', () async {
    model.replies.add((error: null, raw: {
      'reply': '记下了。小何是谁？',
      'links': [
        {'a': '林知夏', 'b': '周屿', 'labels': ['同门', '室友'], 'say': '林知夏和周屿是同门，也住一起。'},
        {'a': '周屿', 'b': '小何', 'labels': ['朋友'], 'say': '周屿和小何是朋友。'},
        {'a': '周屿', 'b': '陈默', 'labels': <String>[], 'say': '陈默带周屿做实验。'},
      ],
      'mine': [
        {'who': '林知夏', 'relations': ['对象', '同门']},
        {'who': '小何', 'relations': ['同学']},
      ],
    }));
    final out = await askPeopleChat(s, '林知夏是我对象也是同门……', people: people, chat: model, tzName: tz);
    expect(out.error, isNull);
    expect([for (final g in out.got) g.text], ['林知夏、周屿：同门、室友', '周屿、陈默：陈默带周屿做实验。', '林知夏 是你的对象、同门']);
    expect((await link('a', 'b'))!.labels, ['同门', '室友']);
    expect((await link('b', 'c'))!.said, 1);
    expect(await values('a', relationLabel), ['对象', '同门']);
    await undoCommands(s).undo(out.got.first.command);
    expect(await link('a', 'b'), isNull);
    expect([for (final g in (await readPeopleChat(s)).single.got) g.undone], [true, false, false]);

    // 第二轮带上前一轮和正在说的两个人；清空以后不再带
    model.always = (error: null, raw: {'reply': '好。', 'links': <Object?>[], 'mine': <Object?>[]});
    await askPeopleChat(s, '还是朋友', people: people, chat: model, tzName: tz, about: ('b', 'c'));
    expect('${model.calls.last}', allOf(contains('小何是谁'), contains('正在说这两个人：周屿、陈默')));
    await clearPeopleChat(s);
    expect(await readPeopleChat(s), isEmpty);
    await askPeopleChat(s, '你好', people: people, chat: model, tzName: tz);
    expect('${model.calls.last}', isNot(contains('小何是谁')));
    expect(await values('a', relationLabel), ['对象', '同门'], reason: '记下的照样算');
  });

  test('服务出错：说清楚原因，什么都不记', () async {
    model.replies.add((error: ProviderErrorKind.timeout, raw: null));
    final out = await askPeopleChat(s, '他们是朋友', people: people, chat: model, tzName: tz);
    expect(out.error, isNotEmpty);
    expect(await readPeopleChat(s), isEmpty);
  });
}
