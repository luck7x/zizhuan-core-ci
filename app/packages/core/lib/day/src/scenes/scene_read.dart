// 全天整理 v2 的有效条目（docs/day-layer-plan.md §4.8，D3b）：AI 条目 + 有效人工修改 → 人物经 people 解析 → 去重。
// 当天页、人物页都只用它；人物页先算有效条目，再按人物过滤（改过人物的条目在新的人那里出现、不在原来的人那里出现）。
import 'dart:convert';

import '../../../infra/src/db/store.dart';
import '../../../people/src/read/person_refs.dart';
import 'scene_overrides.dart';

/// 条目里的一个人：[personId] 非空 = 连到这个人（合并链最终人物）；否则只显示 [text]。
typedef EffectivePerson = ({String? personId, String text, String role});

class EffectiveScene {
  const EffectiveScene({required this.id, required this.kind, required this.ordinal, required this.revision, required this.title, required this.titleEdited,
      required this.time, required this.cardIds, required this.people, required this.peopleEdited, required this.hidden, required this.stale});
  final String id, kind, title;
  final int ordinal, revision;
  final bool titleEdited, peopleEdited, hidden;
  final Map<String, Object?> time;
  final List<String> cardIds; // 可见的出处卡片（未删除），按首次出现
  final List<EffectivePerson> people;

  /// 发布后出处有改动（来源失效，或出处卡片的版本变了）：显示"内容已改"，不可编辑。
  final bool stale;

  bool get editable => !stale;
}

/// 某天的有效条目（active，至少有一处可见来源），按种类、顺序排好。[includeHidden]：带上用户隐藏的（"已隐藏的 N 条"）。
Future<List<EffectiveScene>> readEffectiveScenes(Store s, String date, {bool includeHidden = false}) async {
  final scenes = await s.q("SELECT * FROM day_scenes WHERE logical_date=? AND state='active' ORDER BY kind, ordinal, id", [date]);
  if (scenes.isEmpty) return const [];
  final ids = [for (final r in scenes) r['id'] as String], marks = List.filled(ids.length, '?').join(',');
  final sources = <String, List<Row>>{};
  for (final r in await s.q(
      'SELECT x.*, c.revision AS current_revision, c.deleted_utc_ms, c.record_date FROM day_scene_sources x JOIN cards c ON c.id = x.card_id '
      'WHERE x.scene_id IN ($marks) ORDER BY x.scene_id, x.card_id, x.span_start', ids)) {
    sources.putIfAbsent(r['scene_id'] as String, () => []).add(r);
  }
  // 发布时每张出处卡片的版本：之后改过（即使来源已搬到新坐标）就是"内容已改"
  final publishIds = {for (final r in scenes) r['publish_id'] as String}.toList();
  final published = {
    for (final r in await s.q('SELECT id, card_revisions_json FROM day_publishes WHERE id IN (${List.filled(publishIds.length, '?').join(',')})', publishIds))
      r['id'] as String: (jsonDecode(r['card_revisions_json'] as String) as Map).cast<String, Object?>(),
  };
  final aiPeople = <String, List<Row>>{};
  for (final r in await s.q('SELECT * FROM day_scene_people WHERE scene_id IN ($marks) ORDER BY scene_id, ordinal', ids)) {
    aiPeople.putIfAbsent(r['scene_id'] as String, () => []).add(r);
  }
  final overrides = <String, List<SceneOverride>>{};
  for (final r in await s.q('SELECT * FROM day_scene_overrides WHERE scene_id IN ($marks) AND revoked_utc_ms IS NULL ORDER BY created_utc_ms, id', ids)) {
    overrides.putIfAbsent(r['scene_id'] as String, () => []).add(SceneOverride(r['id'] as String, r['operation'] as String,
        r['value_json'] == null ? null : jsonDecode(r['value_json'] as String), r['created_utc_ms'] as int, state: r['remap_state'] as String));
  }

  // 先叠加人工层，再一次性解析全部人物引用与人工选定的人
  final displays = {for (final r in scenes) r['id'] as String: applySceneOverrides(r['title'] as String, overrides[r['id']] ?? const [], others: r['kind'] == 'others')};
  final groups = <List<CardPersonRef>>[], slots = <(String, int, String)>[]; // (条目, 第几个人, 角色)
  final chosen = <String>{};
  for (final id in ids) {
    final d = displays[id]!;
    if (d.people != null) {
      for (final (i, p) in d.people!.indexed) {
        if (p.personId != null) {
          chosen.add(p.personId!);
        } else {
          groups.add([p.ref!]);
          slots.add((id, i, p.role));
        }
      }
    } else {
      for (final r in aiPeople[id] ?? const <Row>[]) {
        groups.add([for (final x in jsonDecode(r['refs_json'] as String) as List) ?CardPersonRef.parse(x)]);
        slots.add((id, r['ordinal'] as int, r['role'] as String));
      }
    }
  }
  final resolved = await resolvePersonRefGroups(s, groups), heads = await finalPersonIds(s, chosen);
  final byRef = <(String, int), ResolvedPersonRef?>{for (var k = 0; k < slots.length; k++) (slots[k].$1, slots[k].$2): resolved[k]};
  final names = {
    if (heads.values.whereType<String>().isNotEmpty)
      for (final r in await s.q('SELECT id, display_name FROM people WHERE id IN (${List.filled(heads.values.whereType<String>().toSet().length, '?').join(',')})',
          heads.values.whereType<String>().toSet().toList()))
        r['id'] as String: r['display_name'] as String,
  };

  final out = <EffectiveScene>[];
  for (final r in scenes) {
    final id = r['id'] as String, d = displays[id]!;
    if (d.hidden && !includeHidden) continue;
    final src = sources[id] ?? const <Row>[];
    final visible = [for (final x in src) if (x['deleted_utc_ms'] == null && x['record_date'] == date) x];
    if (visible.isEmpty) continue; // 出处卡片都删了或移到别的日子：不显示
    final atPublish = published[r['publish_id']] ?? const <String, Object?>{};
    final stale = src.any((x) => x['state'] != 'ok' || x['card_revision'] != x['current_revision']) ||
        visible.any((x) => atPublish[x['card_id']] != null && atPublish[x['card_id']] != x['current_revision']);
    final people = <EffectivePerson>[];
    void add(EffectivePerson p) {
      final at = people.indexWhere((q) => p.personId != null ? q.personId == p.personId : (q.personId == null && q.text == p.text));
      if (at < 0) {
        people.add(p);
      } else if (p.role == 'with' && people[at].role != 'with') {
        people[at] = (personId: people[at].personId, text: people[at].text, role: 'with'); // 同一人参与优先
      }
    }

    if (d.people != null) {
      for (final (i, p) in d.people!.indexed) {
        if (p.personId != null) {
          final head = heads[p.personId];
          if (head != null) add((personId: head, text: names[head] ?? '', role: p.role));
        } else if (byRef[(id, i)] case final x?) {
          add((personId: x.personId, text: x.text, role: p.role));
        }
      }
    } else {
      for (final p in aiPeople[id] ?? const <Row>[]) {
        if (byRef[(id, p['ordinal'] as int)] case final x?) add((personId: x.personId, text: x.text, role: p['role'] as String));
      }
    }
    out.add(EffectiveScene(
      id: id, kind: r['kind'] as String, ordinal: r['ordinal'] as int, revision: r['revision'] as int,
      title: d.title, titleEdited: d.titleEdited, time: (jsonDecode(r['time_json'] as String) as Map).cast<String, Object?>(),
      cardIds: [...{for (final x in visible) x['card_id'] as String}], people: people, peopleEdited: d.peopleEdited, hidden: d.hidden, stale: stale,
    ));
  }
  return out;
}

/// 两个日期（含）之间大家在一起的时间线条目，给分组建议用（由装配注入 people，extraction-retire-plan §6）。
/// 只算当前有效、没隐藏、内容没改过、出处卡片都还在这一天的条目；只取一起参与（with）且已确认的人。同一条目只算一次。
Future<List<({String id, String title, Set<String> cards, Set<String> people})>> readSharedScenes(Store s, String from, String to) async {
  final gone = {
    for (final r in await s.q('SELECT DISTINCT x.scene_id FROM day_scene_sources x JOIN day_scenes d ON d.id = x.scene_id JOIN cards c ON c.id = x.card_id '
        'WHERE d.logical_date>=? AND d.logical_date<=? AND (c.deleted_utc_ms IS NOT NULL OR c.record_date<>d.logical_date)', [from, to]))
      r['scene_id'],
  };
  return [
    for (final d in await s.q("SELECT DISTINCT logical_date FROM day_scenes WHERE state='active' AND kind='timeline' AND logical_date>=? AND logical_date<=? ORDER BY logical_date", [from, to]))
      for (final scene in await readEffectiveScenes(s, d['logical_date'] as String))
        if (scene.kind == 'timeline' && !scene.stale && !gone.contains(scene.id))
          (id: scene.id, title: scene.title, cards: scene.cardIds.toSet(), people: {for (final p in scene.people) if (p.role == 'with') ?p.personId}),
  ];
}

/// 人物页：这个人在哪些日子的有效条目里（先算有效条目再过滤）。候选日子 = 他在 card_people 出现过的日子 ∪ 人工把他写进条目的日子。
Future<List<({String date, EffectiveScene scene, String role})>> readPersonScenes(Store s, String personId) async {
  final seen = await s.q('SELECT DISTINCT c.record_date, m.person_id FROM card_people m JOIN cards c ON c.id = m.card_id '
      'WHERE c.deleted_utc_ms IS NULL AND m.person_id IS NOT NULL');
  final heads = await finalPersonIds(s, [for (final r in seen) r['person_id'] as String]);
  final dates = {
    for (final r in seen) if (heads[r['person_id']] == personId) r['record_date'] as String,
    // 人工改过人物的日子都算候选（选的人可能后来被合并，按 id 找不到），最后按有效条目过滤
    for (final r in await s.q("SELECT DISTINCT logical_date FROM day_scene_overrides WHERE operation='set_people' AND revoked_utc_ms IS NULL"))
      r['logical_date'] as String,
  }.toList()
    ..sort((a, b) => b.compareTo(a));
  final out = <({String date, EffectiveScene scene, String role})>[];
  for (final date in dates) {
    for (final sc in await readEffectiveScenes(s, date)) {
      final me = sc.people.where((p) => p.personId == personId).firstOrNull;
      if (me != null) out.add((date: date, scene: sc, role: me.role));
    }
  }
  return out;
}
