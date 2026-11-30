// 一天整理条目的人工层（docs/day-layer-plan.md §4.1、§4.3，D3a）：值格式校验、同操作按先后折叠、叠加出显示值。纯函数，不读库。
// 人工层只决定显示值；AI 原值（标题、人物）每次发布照常更新，撤销或丢弃覆盖后看到的是最新 AI 结果。

import '../../../people/src/read/person_refs.dart';

const sceneOperations = {'hide', 'set_title', 'set_people'};
const maxSceneTitle = 40;

/// 一条未撤销的人工修改（已撤销的不传进来）。
class SceneOverride {
  const SceneOverride(this.id, this.operation, this.value, this.createdUtcMs, {this.state = 'ok'});
  final String id, operation; // hide / set_title / set_people
  final Object? value; // 已解码的 value_json
  final int createdUtcMs;
  final String state; // ok / needs_review / orphaned
}

/// 人工选定的一个人：已确认的人（[personId]），或某卡里的一个称呼（[ref]，与 AI 关联同形的人物引用，带 card_revision 与 selectors）。
typedef ScenePerson = ({String? personId, CardPersonRef? ref, String role});

/// 叠加后的显示值。[titleEdited] / [peopleEdited]：显示值来自人工修改。
typedef SceneDisplay = ({bool hidden, String title, bool titleEdited, List<ScenePerson>? people, bool peopleEdited});

/// 标题：去首尾空白后非空、不超过 [maxSceneTitle] 个字符（按 Unicode 码点数）；不合格 → null。
String? normalizeSceneTitle(Object? value) {
  if (value is! String) return null;
  final t = value.trim();
  return t.isEmpty || t.runes.length > maxSceneTitle ? null : t;
}

/// 人物组：每个人要么是 person_id，要么是 ref（严格格式）；角色在 [roles] 里；按身份去重（先出现的为准）。不合格 → null。
List<ScenePerson>? normalizeScenePeople(Object? value, {Set<String> roles = const {'with', 'mentioned'}}) {
  if (value is! List) return null;
  final out = <ScenePerson>[], seen = <String>{};
  for (final p in value) {
    if (p is! Map || p.keys.any((k) => !const {'person_id', 'ref', 'role'}.contains(k))) return null;
    final person = p['person_id'], role = p['role'];
    if (role is! String || !roles.contains(role)) return null;
    final ScenePerson x;
    if (person is String && person.isNotEmpty && !p.containsKey('ref')) {
      x = (personId: person, ref: null, role: role);
    } else if (person == null) {
      final ref = CardPersonRef.parse(p['ref'], strict: true);
      if (ref == null) return null;
      x = (personId: null, ref: ref, role: role);
    } else {
      return null;
    }
    if (seen.add(x.personId != null ? 'person:${x.personId}' : 'ref:${x.ref!.identity}')) out.add(x);
  }
  return out;
}

/// 写入前的值校验：hide 无值；set_title 为 {"title"}；set_people 为人物数组。返回规范化后的值（hide 为 null），不合格抛 [ArgumentError]。
Object? normalizeSceneOverrideValue(String operation, Object? value, {bool others = false}) {
  switch (operation) {
    case 'hide':
      if (value != null) throw ArgumentError('hide 不带值');
      return null;
    case 'set_title':
      final t = value is Map ? normalizeSceneTitle(value['title']) : null;
      if (t == null) throw ArgumentError('标题不合格');
      return {'title': t};
    case 'set_people':
      final people = normalizeScenePeople(value, roles: others ? const {'subject'} : const {'with', 'mentioned'});
      if (people == null) throw ArgumentError('人物不合格');
      return [
        for (final p in people) {if (p.personId != null) 'person_id': p.personId, if (p.ref != null) 'ref': p.ref!.toJson(), 'role': p.role},
      ];
    default:
      throw ArgumentError('未知操作 $operation');
  }
}

/// 同一操作按 (createdUtcMs, id) 取最后一条；只用 state = ok 的。
Map<String, SceneOverride> foldSceneOverrides(Iterable<SceneOverride> overrides) {
  final out = <String, SceneOverride>{};
  for (final o in overrides) {
    if (o.state != 'ok' || !sceneOperations.contains(o.operation)) continue;
    final old = out[o.operation];
    if (old == null || o.createdUtcMs > old.createdUtcMs || (o.createdUtcMs == old.createdUtcMs && o.id.compareTo(old.id) > 0)) out[o.operation] = o;
  }
  return out;
}

/// 叠加：[aiTitle] 是 AI 原标题；人物不改时 people 为 null（调用方用 AI 的人物关联）。
SceneDisplay applySceneOverrides(String aiTitle, Iterable<SceneOverride> overrides, {bool others = false}) {
  final f = foldSceneOverrides(overrides);
  final title = f['set_title'] == null ? null : normalizeSceneTitle((f['set_title']!.value as Map?)?['title']);
  final people = f['set_people'] == null ? null : normalizeScenePeople(f['set_people']!.value, roles: others ? const {'subject'} : const {'with', 'mentioned'});
  return (hidden: f.containsKey('hide'), title: title ?? aiTitle, titleEdited: title != null, people: people, peopleEdited: people != null);
}
