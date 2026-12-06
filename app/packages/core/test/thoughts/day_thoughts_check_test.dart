// 想法任务的输入快照、输出校验与归并（docs/thoughts-plan.md §5 T4b）：纯函数，不读写数据库。
import 'dart:convert';
import 'dart:io';

import 'package:test/test.dart';
import 'package:timezone/data/latest.dart' as tzdata;
import 'package:zizhuan_core/base/src/clauses.dart';
import 'package:zizhuan_core/thoughts/src/ai/day_thoughts_assets.dart';
import 'package:zizhuan_core/thoughts/src/commands/thoughts.dart' show thoughtTextHash;
import 'package:zizhuan_core/thoughts/src/jobs/day_thoughts_check.dart';
import 'package:zizhuan_core/thoughts/src/jobs/day_thoughts_input.dart';

ThoughtDayInput input(List<String> texts, {List<int>? inputs, List<ThoughtEvent> events = const []}) => ThoughtDayInput('2026-11-28', 'h', [
      for (final (i, t) in texts.indexed)
        ThoughtCard(key: 'c${i + 1}', id: 'k${i + 1}', revision: 1, text: t, tz: 'Asia/Shanghai', boundaryMin: 240,
            inputUtcMs: inputs?[i] ?? DateTime.utc(2026, 11, 28, 2 + i).millisecondsSinceEpoch,
            clauses: [for (final (j, (a, b)) in splitClauses(t).indexed) ThoughtClause('c${i + 1}.${j + 1}', 'c${i + 1}', a, b)]),
    ], events: events);

Map<String, Object?> out(List<(String, String)> spans) => {'thoughts': [for (final (a, b) in spans) {'from': a, 'to': b}]};

void main() {
  setUpAll(tzdata.initializeTimeZones);

  test('随包的提示词与 schema 和 lab/model-contract 逐字一致（改了来源要重新运行 tools/gen_day_thoughts_assets.py）', () {
    expect(dayThoughtsPrompt, File('../../../lab/model-contract/day_thoughts_v2.prompt.md').readAsStringSync());
    expect(dayThoughtsSchema, jsonDecode(File('../../../lab/model-contract/day_thoughts_v2.schema.json').readAsStringSync()));
    expect(dayThoughtsPrompt, allOf(contains('拿不准就不划'), contains('把卡片挂到用户的"大事"上')));
  });

  test('用户消息：日期与日界线、按记录时间的卡片、次日标记、带编号的小句；只有卡片快照', () {
    final i = input(['今天跑了五公里。坚持比速度重要。', '睡前想到：慢就是快。'], inputs: [
      DateTime.utc(2026, 11, 28, 2).millisecondsSinceEpoch, // 上海 10:00
      DateTime.utc(2026, 11, 28, 17, 30).millisecondsSinceEpoch, // 上海次日 01:30，仍属这一天
    ]);
    expect(i.userMessage(), '日期：2026-11-28（这一天从 04:00 到次日 04:00）\n卡片（按记录时间）：\n'
        '[c1] 记录于 10:00\nc1.1 今天跑了五公里。\nc1.2 坚持比速度重要。\n'
        '[c2] 记录于 次日 01:30\nc2.1 睡前想到：慢就是快。');
  });

  group('校验', () {
    test('部分与整卡：正文按原文截取，整卡记 whole', () {
      final r = checkDayThoughts(out([('c1.2', 'c1.2'), ('c2.1', 'c2.2')]), input(['今天跑步。坚持比速度重要。', '我想明白了，，不必事事回应。']));
      expect(r.structural, isEmpty);
      expect([for (final k in r.kept) (k.cardId, k.text, k.whole)], [('k1', '坚持比速度重要。', false), ('k2', '我想明白了，，不必事事回应。', true)]);
      expect(r.kept.first.start, 5);
    });

    test('编号按快照顺序比较：c1.2 到 c1.10 合法；倒序、不存在、跨卡丢掉', () {
      final long = [for (var n = 1; n <= 10; n++) '第$n句。'].join();
      final r = checkDayThoughts(out([('c1.2', 'c1.10'), ('c1.10', 'c1.2'), ('c9.1', 'c9.1'), ('c1.1', 'c2.1')]), input([long, '另一张。']));
      expect([for (final k in r.kept) k.text], [[for (var n = 2; n <= 10; n++) '第$n句。'].join()]);
      expect(r.dropped, ['倒序 c1.10–c1.2', '编号不存在 c9.1–c9.1', '跨卡片 c1.1–c2.1']);
    });

    test('重叠、重复、每卡最多 2 段', () {
      final r = checkDayThoughts(out([('c1.1', 'c1.2'), ('c1.2', 'c1.3'), ('c1.1', 'c1.2'), ('c1.3', 'c1.3'), ('c1.4', 'c1.4')]),
          input(['一。二。三。四。']));
      expect([for (final k in r.kept) k.text], ['一。二。', '三。']);
      expect(r.dropped, ['重叠 c1.2–c1.3', '重叠 c1.1–c1.2', '超过每卡 2 段 c1.4–c1.4']);
    });

    test('CRLF、首尾空白、emoji：位置是 UTF-16，首尾空白收紧', () {
      final text = '早上吃了🍜。\r\n  其实一个人吃饭也挺好。  \r\n';
      final r = checkDayThoughts(out([('c1.2', 'c1.2')]), input([text]));
      final k = r.kept.single;
      expect(k.text, '其实一个人吃饭也挺好。');
      expect(text.substring(k.start, k.end), k.text);
      expect(k.start, text.indexOf('其实'));
      expect(k.whole, isFalse);
    });

    test('挂大事：卡片与大事编号都在才留、去重；数组被写成字符串先解码；缺 links 当没有', () {
      final day = input(['改论文。', '跑步。'], events: [(key: 'E1', id: 'ev-thesis', name: '写毕业论文', note: '')]);
      final r = checkDayThoughts({'thoughts': '[]', 'links': '[{"card":"c1","event":"E1"},{"card":"c1","event":"E1"},{"card":"c9","event":"E1"},{"card":"c2","event":"E7"}]'}, day);
      expect(r.structural, isEmpty);
      expect(r.links, [(cardId: 'k1', cardRevision: 1, eventId: 'ev-thesis')]);
      expect(r.dropped, ['挂大事编号不存在 c9→E1', '挂大事编号不存在 c2→E7']);
      expect(checkDayThoughts({'thoughts': []}, day).links, isEmpty);
      expect(checkDayThoughts({'thoughts': '不是 JSON'}, day).structural, isNotEmpty);
      expect(day.userMessage(), startsWith('进行中的大事：\nE1 写毕业论文\n日期：2026-11-28'));
    });

    test('结构不对：交给返修，不逐条判断；零候选合法', () {
      expect(checkDayThoughts({'thoughts': [{'from': 'c1.1'}]}, input(['一。'])).structural, isNotEmpty);
      expect(checkDayThoughts('不是对象', input(['一。'])).structural, isNotEmpty);
      final none = checkDayThoughts({'thoughts': []}, input(['一。']));
      expect(none.structural, isEmpty);
      expect(none.kept, isEmpty);
      expect(none.dropped, isEmpty);
    });
  });

  group('归并', () {
    final day = input(['别急。中间。别急。']);
    final first = checkDayThoughts(out([('c1.1', 'c1.1')]), day).kept.single, third = checkDayThoughts(out([('c1.3', 'c1.3')]), day).kept.single;
    Map<String, Object?> cand(String id, ThoughtSpan k, String state) =>
        {'id': id, 'card_id': k.cardId, 'card_revision': k.cardRevision, 'span_start': k.start, 'span_end': k.end, 'text_hash': thoughtTextHash(k.text), 'state': state};

    test('对应上的 open 保留；没再找到的 open 失效；新的新建（同卡重复文字靠位置区分）', () {
      final m = mergeDayThoughts([third], day, existing: [cand('old', first, 'open')], rejected: {}, saved: []);
      expect(m.create.map((k) => k.start), [third.start]);
      expect(m.keep, isEmpty);
      expect(m.invalidate, ['old']);
      final again = mergeDayThoughts([first], day, existing: [cand('old', first, 'open')], rejected: {}, saved: []);
      expect(again.create, isEmpty);
      expect(again.keep, ['old']);
      expect(again.invalidate, isEmpty);
    });

    test('被拒的、已收的、与已存想法重叠的不再出现', () {
      final rejected = mergeDayThoughts([first], day, existing: [], rejected: {('k1', thoughtTextHash('别急。'))}, saved: []);
      expect(rejected.create, isEmpty);
      final terminal = mergeDayThoughts([first, third], day, existing: [cand('a', first, 'accepted'), cand('r', third, 'rejected')], rejected: {}, saved: []);
      expect(terminal.create, isEmpty);
      final overlapSaved = mergeDayThoughts([first], day, existing: [], rejected: {}, saved: [('k1', 1, 0, 2, '别急。')]);
      expect(overlapSaved.create, isEmpty);
    });

    test('来源卡改过（版本号变了）：已存 / 已收的按原文对应，同一句不再出现；原文不同的照常新建', () {
      final savedOld = mergeDayThoughts([first], day, existing: [], rejected: {}, saved: [('k1', 0, 9, 12, '别急。')]);
      expect(savedOld.create, isEmpty, reason: '改了别处或前面插了字：位置不可比，原文相同就是同一句');
      final savedOther = mergeDayThoughts([first], day, existing: [], rejected: {}, saved: [('k1', 0, 3, 6, '中间。')]);
      expect(savedOther.create, hasLength(1));
      final acceptedOld = {...cand('a', first, 'accepted'), 'card_revision': 0, 'span_start': 9, 'span_end': 12};
      expect(mergeDayThoughts([first], day, existing: [acceptedOld], rejected: {}, saved: []).create, isEmpty);
      final otherCard = {...acceptedOld, 'card_id': 'k2'};
      expect(mergeDayThoughts([first], day, existing: [otherCard], rejected: {}, saved: []).create, hasLength(1), reason: '别的卡片不挡');
    });

    test('失效候选不阻止新建；终态和失效的旧候选不会被这次归并改动', () {
      final m = mergeDayThoughts([first], day, existing: [cand('x', first, 'invalidated'), cand('acc', third, 'accepted')], rejected: {}, saved: []);
      expect(m.create, hasLength(1));
      expect(m.invalidate, isEmpty);
    });
  });
}
