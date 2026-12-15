// 按天认人：随包的提示词与结构、整批的结构检查、一张卡里的称呼与位置（docs/extraction-retire-plan.md §3.3、§3.5；v3 的分类与提示见
// docs/person-knowledge-plan.md §2）。全部虚构。
import 'dart:convert';
import 'dart:io';

import 'package:test/test.dart';
import 'package:zizhuan_core/people/src/ai/person_network_assets.dart';
import 'package:zizhuan_core/people/src/domain/day_people_check.dart';

Map person(String name, {String note = '', String role = 'with', String kind = 'new', String p = ''}) =>
    {'name': name, 'kind': kind, 'person': p, 'note': note, 'role': role};
DayPeopleReply check(Object? raw, List<String> ids, [Map<String, String> persons = const {}]) => checkDayPeople(raw, ids, persons: persons);
Map reply(Map<String, List<Map>> cards) => {'cards': [for (final e in cards.entries) {'card': e.key, 'people': e.value}]};

void main() {
  test('随包的提示词与结构和定稿的实验版逐字一致', () {
    String lab(String path) => File('../../../lab/$path').readAsStringSync();
    expect(dayPeopleV3Prompt, lab('model-contract/day_people_v3.prompt.md'));
    expect(dayPeopleV3Schema, jsonDecode(lab('model-contract/day_people_v3.schema.json')));
  });

  group('整批的结构', () {
    test('合格：各编号对上，没有人的卡是空数组', () {
      final r = check(reply({'c1': [person('小郝')], 'c2': []}), ['c1', 'c2']);
      expect([r.fatal, r.missing], [isEmpty, isEmpty]);
      expect([r.cards['c1'], r.cards['c2']], [hasLength(1), isEmpty]);
    });

    test('缺卡只列进 missing，不算整份不合格', () {
      final r = check(reply({'c2': []}), ['c1', 'c2', 'c3']);
      expect([r.fatal, r.missing], [isEmpty, ['c1', 'c3']]);
    });

    test('整份不合格：不是对象、cards 不是数组（含写成字符串）、编号多余或重复、条目缺字段、role 不合法', () {
      List<String> fatal(Object? raw) => check(raw, ['c1']).fatal;
      for (final raw in [null, 'x', [], {}, {'cards': '[]'}, {'cards': null}]) {
        expect(fatal(raw), ['cards 必须是数组'], reason: '$raw');
      }
      expect(fatal(reply({'c1': [], 'c9': []})), [contains('c9 不是')]);
      expect(fatal({'cards': [{'card': 'c1', 'people': []}, {'card': 'c1', 'people': []}]}), [contains('c1 出现了两次')]);
      expect(fatal({'cards': [{'card': 'c1'}]}), [contains('people')]);
      expect(fatal({'cards': ['c1']}), [contains('people')]);
      for (final bad in [{'name': '小郝', 'role': 'with'}, {'name': 1, 'note': '', 'role': 'with'}, person('小郝', role: 'participant'), '小郝']) {
        expect(fatal({'cards': [{'card': 'c1', 'people': [bad]}]}), [contains('role 不是')], reason: '$bad');
      }
      for (final bad in [person('小郝', kind: 'friend'), {'name': '小郝', 'note': '', 'role': 'with'}]) {
        expect(fatal({'cards': [{'card': 'c1', 'people': [bad]}]}), [contains('kind 不是')], reason: '$bad');
      }
    });

    test('只有 known、new 算人；known 的档案编号换成人物 id 记成提示（写成"P2 林晓"也认），编号对不上的不记', () {
      final r = check(
          reply({
            'c1': [
              person('对象', kind: 'known', p: 'P2'),
              person('阿杰'),
              person('舍友', kind: 'generic'),
              person('某博主', kind: 'public'),
              person('豆包', kind: 'ai_or_product'),
              person('他妈', kind: 'not_person'),
              person('老韩', kind: 'known', p: 'P9'),
              person('小郝', kind: 'new', p: 'P1'),
              person('林姐', kind: 'known', p: 'P2 林晓'),
            ],
          }),
          ['c1'],
          {'P1': 'id-hao', 'P2': 'id-lin'});
      expect(r.fatal, isEmpty);
      expect([for (final p in r.cards['c1']!) (p['name'], p['hint'])], [('对象', 'id-lin'), ('阿杰', null), ('老韩', null), ('小郝', null), ('林姐', 'id-lin')]);
    });
  });

  group('一张卡里的称呼与位置', () {
    List<String> show(String text, List<Map> raw) =>
        [for (final p in resolveDayPeople(text, raw).people) '${p.name}|${p.note}|${p.role}|${p.spans.map((a) => '${a.$1}-${a.$2}').join(',')}'];

    test('不在原文里的、空的、代词和"我"丢弃；首尾空白去掉；with 转成 participant', () {
      final r = resolveDayPeople('今天和小郝吃饭，他请客。', [person('小郝 '), person('小赫'), person(' '), person('他'), person('我', role: 'mentioned')]);
      expect([for (final p in r.people) (p.name, p.role)], [('小郝', 'participant')]);
      expect(r.dropped, ['小赫', '', '他', '我']);
      expect(show('听说阿伦升职了', [person('阿伦', role: 'mentioned')]), ['阿伦||mentioned|2-4']);
    });

    test('嵌套的称呼：长的先占位，短的只算单独出现的地方；只出现在更长称呼里的丢弃', () {
      expect(show('周若彤来了，若彤还带了蛋糕。', [person('若彤'), person('周若彤')]), ['周若彤||participant|0-3', '若彤||participant|6-8']);
      final r = resolveDayPeople('周若彤来了。', [person('若彤'), person('周若彤')]);
      expect([[for (final p in r.people) p.name], r.dropped], [['周若彤'], ['若彤']]);
    });

    test('同一个称呼合成一条：一处 with 就算在场，位置取全部', () {
      expect(show('小郝走了，又想起小郝。', [person('小郝', role: 'mentioned'), person('小郝')]), ['小郝||participant|0-2,8-10']);
    });

    test('说明：非空的都相同才保留，有不同就留空', () {
      const text = '马老师讲完，另一位马老师接着讲。';
      List<String> note(List<String> notes) => [for (final p in resolveDayPeople(text, [for (final n in notes) person('马老师', note: n)]).people) p.note];
      expect(note(['数学老师', '数学老师']), ['数学老师']);
      expect(note(['', '数学老师']), ['数学老师']);
      expect(note(['数学老师', '英语老师']), ['']);
      expect(note(['', '']), ['']);
    });

    test('全角和半角算同一个称呼，两种写法的位置都算，名字取最先出现的写法', () {
      expect(show('Ｋevin来过，Kevin又走了。', [person('Kevin'), person('Ｋevin', note: '同事')]), ['Ｋevin|同事|participant|0-5,8-13']);
    });

    test('结果与模型输出的顺序无关，按第一处位置排', () {
      const text = '阿南和若溪都在，后来大刘也来了。';
      final a = show(text, [person('大刘'), person('若溪'), person('阿南')]), b = show(text, [person('阿南'), person('大刘'), person('若溪')]);
      expect(a, b);
      expect([for (final x in a) x.split('|').first], ['阿南', '若溪', '大刘']);
    });

    test('重复出现、自己和自己重叠、换行、表情符号：只取合法且不重叠的位置', () {
      expect(show('小郝\n小郝，小郝！', [person('小郝')]), ['小郝||participant|0-2,3-5,6-8']);
      expect(show('圆圆圆来了', [person('圆圆')]), ['圆圆||participant|0-2'], reason: '重叠的第二处不算');
      expect(show('🏀和阿哲打球🏀', [person('阿哲')]), ['阿哲||participant|3-5'], reason: 'UTF-16 位置，表情占两个');
      final family = resolveDayPeople('👨‍👩‍👧合影', [person('👩')]);
      expect([family.people, family.dropped], [isEmpty, ['👩']], reason: '不能落在一个组合表情中间');
    });

    test('提示：同一写法几条时取第一条非空的；转成认人输入时带上', () {
      const text = '和对象吃饭，对象买单。';
      final found = resolveDayPeople(text, [person('对象'), {...person('对象'), 'hint': 'id-lin'}, {...person('对象'), 'hint': 'id-x'}]).people;
      expect([for (final p in found) (p.name, p.hint)], [('对象', 'id-lin')]);
      expect([for (final r in dayPeopleInput(text, found).refs) r.hint], ['id-lin']);
    });

    test('转成认人输入：整卡一段，每个称呼一条提及，顺序与位置照搬', () {
      const text = '和小郝、若溪吃饭，小郝买单。';
      final input = dayPeopleInput(text, resolveDayPeople(text, [person('若溪', note: '室友', role: 'mentioned'), person('小郝')]).people);
      expect(input.segmentTexts, [text]);
      expect([for (final r in input.refs) (r.ref, r.surface, r.descriptor)], [('p1', '小郝', ''), ('p2', '若溪', '室友')]);
      expect([for (final o in input.occurrences) (o.ref, o.origin, o.segment, o.role, '${o.spans}')],
          [('p1', 'mention', 0, 'participant', '[(1, 3), (9, 11)]'), ('p2', 'mention', 0, 'mentioned', '[(4, 6)]')]);
    });
  });
}
