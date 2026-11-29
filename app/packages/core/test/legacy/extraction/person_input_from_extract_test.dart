// 抽取输出 → 认人输入（docs/people-plan.md S1）：段序、段内顺序、旧格式按称呼找位置、事实引用排在提及之后、引用不到人的跳过。
import 'package:test/test.dart';
import 'package:zizhuan_core/legacy/extraction/src/projection/person_input_from_extract.dart';

void main() {
  Map extract({List<Map> events = const [], List<Map> milestones = const [], List<Map> relations = const []}) => {
        'segments': [{'text': '和小王吃饭，小王说他要搬家。'}, {'text': '晚上给老李打电话。'}],
        'people': [{'ref': 'p1', 'surface': '小王', 'descriptor': ''}, {'ref': 'p2', 'surface': '老李', 'descriptor': '同事'}],
        'events': events, 'milestones': milestones, 'relations': relations,
      };

  test('提及按段序与段内顺序；带 spans 的原样用，旧格式按称呼依次找；事实引用在后', () {
    final input = cardPersonInputFromExtract(extract(events: [
      {'segment': 1, 'mentions': [{'person': 'p2', 'role': 'participant', 'spans': [[3, 5]]}]},
      {'segment': 0, 'mentions': [{'person': 'p1', 'role': 'participant'}, {'person': null, 'role': 'mentioned'}]},
    ], milestones: [{'segment': 0, 'persons': ['p1']}], relations: [{'segment': 1, 'a': 'p1', 'b': 'p2'}]));
    expect(input.segmentTexts, hasLength(2));
    expect([for (final p in input.refs) (p.ref, p.surface, p.descriptor)], [('p1', '小王', ''), ('p2', '老李', '同事')]);
    // 记录里的 List 按引用比较：位置转成文字再比
    expect([for (final o in input.occurrences) (o.origin, o.ref, o.segment, o.role, '${o.spans}')], [
      ('mention', 'p1', 0, 'participant', '[(1, 3), (6, 8)]'), // 旧格式：段内两处"小王"
      ('mention', 'p2', 1, 'participant', '[(3, 5)]'),
      ('fact', 'p1', 0, null, '[]'),
      ('fact', 'p1', 1, null, '[]'),
      ('fact', 'p2', 1, null, '[]'),
    ]);
  });
}
