// 全天整理 v2 的"他自己的事"校验与写入（docs/day-layer-plan.md §5.2）：合法数组（含空）刷新；任何一条不合格整组本次不刷新、记 warning。
import 'package:test/test.dart';
import 'package:timezone/data/latest.dart' as tzdata;
import 'package:zizhuan_core/base/src/clauses.dart';
import 'package:zizhuan_core/day/src/day_summary_check.dart';
import 'package:zizhuan_core/day/src/day_summary_context.dart';

const text = '晚上和小周吃烤肉，他说下个月要去深圳实习。';

DayInput input() {
  final card = DayCard(key: 'c1', id: 'card1', revision: 1, text: text, tz: 'Asia/Shanghai', boundaryMin: 240,
      inputUtcMs: DateTime.parse('2026-11-10T21:30:00+08:00').millisecondsSinceEpoch);
  final clauses = [for (final (i, (a, b)) in splitClauses(text).indexed) DayClause('c1.${i + 1}', 'c1', a, b, text.substring(a, b))];
  return DayInput('2026-11-10', 'h', [card], clauses, const [DayPerson('P1', '小周', null, [{'card': 'card1', 'pending': 'k', 'surface': '小周'}])]);
}

Map<String, Object?> other({Object? title = '去深圳实习', Object? sources = const ['c1.2'], Object? people = const [{'person': 'P1', 'role': 'subject'}], Object? time = '下个月'}) =>
    {'title': title, 'sources': sources, 'people': people, 'time_text': time};

Map<String, Object?> base() => {
      'overview': {'text': '和小周吃烤肉', 'sources': ['c1.1']},
      'timeline': [{'title': '和小周吃烤肉', 'slot': '晚上', 'slot_basis': 'stated', 'time_text': '', 'time_end_text': '', 'sources': ['c1.1'], 'people': [{'person': 'P1', 'role': 'with'}]}],
      'backstory': [], 'plans': [], 'reflections': [],
    };

void main() {
  setUpAll(tzdata.initializeTimeZones);

  test('合格：规范化（主角角色 subject，时间词在出处里才保留）', () {
    final r = checkDayOthers([other(), other(title: '找房子', time: '明年')], input());
    expect(r.ok, isTrue);
    expect(r.items, [
      {'title': '去深圳实习', 'sources': ['c1.2'], 'people': [{'person': 'P1', 'role': 'subject'}], 'time_text': '下个月'},
      {'title': '找房子', 'sources': ['c1.2'], 'people': [{'person': 'P1', 'role': 'subject'}]},
    ]);
  });

  test('合法的空数组也刷新（这一天没有他自己的事）', () {
    final r = checkDayOthers(const [], input());
    expect([r.ok, r.items, r.errors], [true, isEmpty, isEmpty]);
  });

  test('任何一条不合格：整组本次不刷新', () {
    for (final bad in [
      other(people: const [{'person': 'P9', 'role': 'subject'}]),
      other(people: const [{'person': 'P1', 'role': 'with'}]),
      other(people: const []),
      other(sources: const []),
      other(sources: const ['c9.1']),
      other(title: ' '),
      other(time: 3),
      '不是对象',
    ]) {
      final r = checkDayOthers([other(), bad], input());
      expect([r.ok, r.items], [false, isEmpty], reason: '$bad');
      expect(r.errors, isNotEmpty);
    }
    expect(checkDayOthers({'title': 'x'}, input()).ok, isFalse, reason: '不是数组');
    expect(checkDayOthers(null, input()).ok, isFalse, reason: '缺这一组');
  });

  test('写入：合格就带 others；不合格不带 others（发布时不刷新这一组）并记 warning；基础层投影去掉 others', () {
    final raw = {...base(), 'others': [other()]};
    expect(dayBaseOf(raw).containsKey('others'), isFalse);
    expect(checkDaySummary(dayBaseOf(raw), input()).hard, isEmpty);
    final good = buildDayItems(dayBaseOf(raw), input(), model: 'm', prompt: 'day_summary_v2', others: checkDayOthers(raw['others'], input()));
    expect([good['prompt'], (good['others'] as List).single['title'], good['warnings']], ['day_summary_v2', '去深圳实习', isEmpty]);
    final bad = buildDayItems(dayBaseOf(raw), input(), model: 'm', others: checkDayOthers([other(sources: const [])], input()));
    expect(bad.containsKey('others'), isFalse);
    expect((bad['warnings'] as List).single, startsWith('"他自己的事"没通过校验'));
    expect(buildDayItems(dayBaseOf(raw), input(), model: 'm').containsKey('others'), isFalse, reason: 'v1 不带');
  });
}
