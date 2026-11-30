// 全天整理 v2 条目的人工修改命令（docs/day-layer-plan.md §4.3、§4.4，D3c）。
// 场景编辑（隐藏、改标题、改人物）要求条目 active、有可见出处、版本相符；改标题与人物还要求出处没改过（陈旧的条目只能隐藏）。
// 覆盖管理（丢弃、恢复这条）不要求条目 active，可跨条目。撤销走通用撤销协议：覆盖表在 commandOwnedTables 里，
// 本命令写入的行作废、本命令作废的行恢复，后续命令作废过的行构成依赖（later_changes）；args.rows 记下涉及的行，清理后撤销 → stale。
import 'dart:convert';

import '../../../base/src/text/text_mapping.dart';
import '../../../infra/src/commands/command_log.dart';
import '../../../infra/src/db/store.dart';
import '../../../people/src/read/person_refs.dart';
import 'scene_overrides.dart';

const daySceneOverrideTable = 'day_scene_overrides';

class DaySceneCommands {
  DaySceneCommands(this.s);
  final Store s;

  Future<String> hide(String sceneId, {required int expectedRevision}) =>
      _edit('hideDayScene', sceneId, expectedRevision, 'hide', null, allowStale: true);

  Future<String> setTitle(String sceneId, String title, {required int expectedRevision}) =>
      _edit('setDaySceneTitle', sceneId, expectedRevision, 'set_title', {'title': title});

  /// [people]：`{person_id, role}` 或 `{ref, role}`（ref 是人物引用，出处须是这一天的卡）。
  Future<String> setPeople(String sceneId, List<Map<String, Object?>> people, {required int expectedRevision}) =>
      _edit('setDayScenePeople', sceneId, expectedRevision, 'set_people', people);

  /// 丢弃人工修改（"找不到位置的修改"、已隐藏条目的"恢复"）：每条都必须仍未撤销。
  Future<String> discard(List<String> overrideIds) => s.tx(() async {
        final ids = overrideIds.toSet().toList();
        if (ids.isEmpty) throw CommandRejected('not_found');
        final rows = await s.q('SELECT id FROM $daySceneOverrideTable WHERE id IN (${List.filled(ids.length, '?').join(',')}) AND revoked_utc_ms IS NULL', ids);
        if (rows.length != ids.length) throw CommandRejected('stale');
        final id = await CommandJournal(s).record('discardDaySceneOverrides', args: {'overrideIds': ids, 'rows': {daySceneOverrideTable: ids}});
        for (final o in ids) {
          await CommandJournal(s).revoke(daySceneOverrideTable, o, id);
        }
        return id;
      });

  /// 撤回这条上的全部未撤销修改（含 needs_review / orphaned），之后显示最新的 AI 结果。
  Future<String> resetScene(String sceneId) => s.tx(() async {
        if ((await s.q('SELECT 1 FROM day_scenes WHERE id=?', [sceneId])).isEmpty) throw CommandRejected('not_found');
        final ids = [for (final r in await s.q('SELECT id FROM $daySceneOverrideTable WHERE scene_id=? AND revoked_utc_ms IS NULL ORDER BY created_utc_ms, id', [sceneId])) r['id'] as String];
        if (ids.isEmpty) throw CommandRejected('empty');
        final id = await CommandJournal(s).record('resetDayScene', args: {'sceneId': sceneId, 'rows': {daySceneOverrideTable: ids}});
        for (final o in ids) {
          await CommandJournal(s).revoke(daySceneOverrideTable, o, id);
        }
        return id;
      });

  Future<String> _edit(String kind, String sceneId, int expectedRevision, String operation, Object? value, {bool allowStale = false}) => s.tx(() async {
        final scenes = await s.q('SELECT * FROM day_scenes WHERE id=?', [sceneId]);
        if (scenes.isEmpty) throw CommandRejected('not_found');
        final scene = scenes.single, date = scene['logical_date'] as String;
        if (scene['state'] != 'active' || scene['revision'] != expectedRevision) throw CommandRejected('stale');
        final sources = await s.q(
            'SELECT x.*, c.content, c.revision AS current_revision, c.deleted_utc_ms FROM day_scene_sources x JOIN cards c ON c.id = x.card_id '
            'WHERE x.scene_id=? ORDER BY x.card_id, x.span_start', [sceneId]);
        final visible = [for (final x in sources) if (x['deleted_utc_ms'] == null) x];
        if (visible.isEmpty) throw CommandRejected('stale');
        final published = (await s.q('SELECT card_revisions_json FROM day_publishes WHERE id=?', [scene['publish_id']])).firstOrNull;
        final atPublish = published == null ? const {} : jsonDecode(published['card_revisions_json'] as String) as Map;
        final stale = sources.any((x) => x['state'] != 'ok' || x['card_revision'] != x['current_revision']) ||
            visible.any((x) => atPublish[x['card_id']] != null && atPublish[x['card_id']] != x['current_revision']);
        if (stale && !allowStale) throw CommandRejected('stale');
        final Object? normalized;
        try {
          normalized = normalizeSceneOverrideValue(operation, value, others: scene['kind'] == 'others');
        } on ArgumentError {
          throw CommandRejected('invalid');
        }
        if (operation == 'set_people') await _checkPeople(normalized as List, date);
        final anchor = [
          for (final x in visible)
            () {
              final a = TextAnchor.at(x['content'] as String, x['span_start'] as int, x['span_end'] as int);
              return {'card_id': x['card_id'], 'card_revision': x['card_revision'], 'span_start': a.start, 'span_end': a.end, 'text': a.text, 'before': a.before, 'after': a.after};
            }(),
        ];
        final rowId = s.newId();
        final id = await CommandJournal(s).record(kind, args: {'sceneId': sceneId, 'operation': operation, 'rows': {daySceneOverrideTable: [rowId]}});
        await CommandJournal(s).insertOwned(daySceneOverrideTable, id, {
          'id': rowId, 'logical_date': date, 'scene_id': sceneId, 'base_scene_revision': expectedRevision, 'anchor_json': jsonEncode(anchor),
          'operation': operation, 'value_json': normalized == null ? null : jsonEncode(normalized), 'remap_state': 'ok', 'created_utc_ms': s.now,
        });
        return id;
      });

  /// 人工选的人：未归档（按合并链取最终人物后检查；people 里的人都是确认过的）；选的称呼的出处须是这一天未删除的卡。
  Future<void> _checkPeople(List people, String date) async {
    final ids = [for (final p in people) if ((p as Map)['person_id'] case final String id) id];
    final heads = await finalPersonIds(s, ids);
    for (final id in ids) {
      final head = heads[id];
      if (head == null) throw CommandRejected('no_person');
      final rows = await s.q('SELECT 1 FROM people WHERE id=? AND archived_utc_ms IS NULL', [head]);
      if (rows.isEmpty) throw CommandRejected('no_person');
    }
    for (final p in people) {
      final ref = (p as Map)['ref'];
      if (ref is! Map) continue;
      final cards = await s.q('SELECT 1 FROM cards WHERE id=? AND record_date=? AND deleted_utc_ms IS NULL', [ref['card'], date]);
      if (cards.isEmpty) throw CommandRejected('invalid');
    }
  }
}
