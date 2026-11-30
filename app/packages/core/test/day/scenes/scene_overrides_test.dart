// 一天整理条目的人工层（docs/day-layer-plan.md §4.1、§4.3，D3a）：值格式、折叠与叠加。
import 'package:test/test.dart';
import 'package:zizhuan_core/day/src/scenes/scene_overrides.dart';

SceneOverride o(String id, String op, Object? value, int at, {String state = 'ok'}) => SceneOverride(id, op, value, at, state: state);

void main() {
  group('值格式', () {
    test('hide 不带值；set_title 去首尾空白、非空、不超过 40 字', () {
      expect(normalizeSceneOverrideValue('hide', null), isNull);
      expect(() => normalizeSceneOverrideValue('hide', {'x': 1}), throwsArgumentError);
      expect(normalizeSceneOverrideValue('set_title', {'title': '  和小周吃烤肉 '}), {'title': '和小周吃烤肉'});
      expect(() => normalizeSceneOverrideValue('set_title', {'title': '   '}), throwsArgumentError);
      expect(() => normalizeSceneOverrideValue('set_title', {'title': '字' * 41}), throwsArgumentError);
      expect(normalizeSceneOverrideValue('set_title', {'title': '字' * 40}), {'title': '字' * 40});
      expect(() => normalizeSceneOverrideValue('set_title', '标题'), throwsArgumentError);
      expect(() => normalizeSceneOverrideValue('rename', null), throwsArgumentError);
    });

    test('set_people：已确认的人或严格格式的人物引用、角色合法、按身份去重（先出现的为准）', () {
      const ref = {'card': 'c1', 'card_revision': 2, 'selectors': ['alias:小王'], 'pending': 'k1', 'surface': '小王'};
      expect(normalizeSceneOverrideValue('set_people', [
        {'person_id': 'p1', 'role': 'with'},
        {'ref': ref, 'role': 'mentioned'},
        {'person_id': 'p1', 'role': 'mentioned'},
        {'ref': {...ref, 'surface': '王'}, 'role': 'with'},
      ]), [
        {'person_id': 'p1', 'role': 'with'},
        {'ref': ref, 'role': 'mentioned'},
      ]);
      expect(normalizeSceneOverrideValue('set_people', []), isEmpty, reason: '清空人物是合法的');
      for (final bad in [
        [{'person_id': 'p1', 'ref': ref, 'role': 'with'}],
        [{'ref': {...ref, 'selectors': []}, 'role': 'with'}],
        [{'ref': {'card': 'c1', 'pending': 'k1', 'surface': '小王'}, 'role': 'with'}],
        [{'ref': {...ref, 'person_id': 'p2'}, 'role': 'with'}],
        [{'person_id': '', 'role': 'with'}],
        [{'person_id': 'p1', 'role': 'subject'}],
        [{'person_id': 'p1'}],
        [{'person_id': 'p1', 'role': 'with', 'extra': 1}],
        ['p1'],
        {'person_id': 'p1', 'role': 'with'},
      ]) {
        expect(() => normalizeSceneOverrideValue('set_people', bad), throwsArgumentError, reason: '$bad');
      }
    });

    test('"他自己的事"的人物只能是 subject', () {
      expect(normalizeSceneOverrideValue('set_people', [{'person_id': 'p1', 'role': 'subject'}], others: true), [{'person_id': 'p1', 'role': 'subject'}]);
      expect(() => normalizeSceneOverrideValue('set_people', [{'person_id': 'p1', 'role': 'with'}], others: true), throwsArgumentError);
    });
  });

  group('折叠与叠加', () {
    test('没有修改：显示 AI 原值，人物沿用 AI 关联（people 为 null）', () {
      final d = applySceneOverrides('吃烤肉', const []);
      expect([d.hidden, d.title, d.titleEdited, d.people, d.peopleEdited], [false, '吃烤肉', false, null, false]);
    });

    test('同一操作按时间、再按 id 取最后一条；hide 与另两种独立', () {
      final d = applySceneOverrides('吃烤肉', [
        o('b', 'set_title', {'title': '第二次'}, 2),
        o('a', 'set_title', {'title': '第一次'}, 1),
        o('c', 'set_title', {'title': '同一时刻 id 大的'}, 2),
        o('h', 'hide', null, 0),
        o('p', 'set_people', [{'person_id': 'p2', 'role': 'with'}], 1),
      ]);
      expect([d.hidden, d.title, d.titleEdited, d.peopleEdited], [true, '同一时刻 id 大的', true, true]);
      expect(d.people, [(personId: 'p2', ref: null, role: 'with')]);
    });

    test('needs_review / orphaned 的修改不生效', () {
      final d = applySceneOverrides('吃烤肉', [
        o('a', 'set_title', {'title': '改过'}, 1, state: 'needs_review'),
        o('h', 'hide', null, 2, state: 'orphaned'),
      ]);
      expect([d.hidden, d.title, d.titleEdited], [false, '吃烤肉', false]);
    });

    test('AI 原值每次发布更新：同一条修改叠在新的 AI 原值上；没有标题修改时显示最新 AI 标题', () {
      final people = [o('p', 'set_people', [{'person_id': 'p1', 'role': 'with'}], 1)];
      expect(applySceneOverrides('新的 AI 标题', people).title, '新的 AI 标题');
      expect(applySceneOverrides('新的 AI 标题', people).people!.single.personId, 'p1');
    });

    test('清空人物也是一种修改（显示为没有人）', () {
      final d = applySceneOverrides('散步', [o('p', 'set_people', const [], 1)]);
      expect([d.people, d.peopleEdited], [isEmpty, true]);
    });
  });
}
