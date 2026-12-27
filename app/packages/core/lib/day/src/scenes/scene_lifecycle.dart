// 全天整理 v2 条目跟着卡片变（docs/day-layer-plan.md §4.5，D3d）：改正文搬来源与锚点、改到别的日子标失效、彻底删除清锚点原文、gone 条目清理。
// 搬动位置不代表内容被重新核实：这一天照常标"待整理"（day_card_collaborator 负责）。
import 'dart:convert';

import '../../../base/src/text/text_mapping.dart';
import '../../../infra/src/db/store.dart';
import 'scene_identity.dart';

const goneRetentionMs = 90 * 24 * 3600 * 1000;

/// 改正文：本卡的有效来源搬到新坐标（搬不了标 stale，平移后重叠的合并）；覆盖锚点里本卡、当前版本的条目搬过去，搬不了保留原值。
/// [byPosition]：AI 校对改掉的就是锚点里的字，按位置搬（文字可以变）；用户改正文时照旧要求那几个字还在。
Future<void> remapDayScenesForEdit(Store s, String cardId, {required String oldText, required String newText, required int oldRevision, required int newRevision,
    bool byPosition = false}) async {
  final mapping = TextMapping(oldText, newText);
  TextAnchor? move(TextAnchor a) => byPosition ? mapping.moved(a) : mapping.remap(a);
  final rows = await s.q("SELECT * FROM day_scene_sources WHERE card_id=? AND state='ok' AND card_revision=? ORDER BY scene_id, span_start", [cardId, oldRevision]);
  final byScene = <String, List<Row>>{};
  for (final r in rows) {
    byScene.putIfAbsent(r['scene_id'] as String, () => []).add(r);
  }
  for (final MapEntry(key: scene, value: xs) in byScene.entries) {
    final moved = <SceneSpan>[];
    final stale = <Row>[];
    for (final x in xs) {
      final a = move(TextAnchor.at(oldText, x['span_start'] as int, x['span_end'] as int));
      if (a == null || a.end <= a.start) {
        stale.add(x);
      } else {
        moved.add((card: cardId, start: a.start, end: a.end));
      }
    }
    await s.x("DELETE FROM day_scene_sources WHERE scene_id=? AND card_id=? AND state='ok' AND card_revision=?", [scene, cardId, oldRevision]);
    for (final x in stale) {
      await s.x("INSERT OR IGNORE INTO day_scene_sources (scene_id,card_id,card_revision,span_start,span_end,state) VALUES (?,?,?,?,?,'stale')",
          [scene, cardId, oldRevision, x['span_start'], x['span_end']]);
    }
    for (final (a, b) in mergeSpans(moved)[cardId] ?? const <(int, int)>[]) {
      // 与已有（失效）来源同起点时以新的为准
      await s.x('DELETE FROM day_scene_sources WHERE scene_id=? AND card_id=? AND span_start=?', [scene, cardId, a]);
      await s.x("INSERT INTO day_scene_sources (scene_id,card_id,card_revision,span_start,span_end,state) VALUES (?,?,?,?,?,'ok')", [scene, cardId, newRevision, a, b]);
    }
  }
  for (final o in await s.q('SELECT id, anchor_json FROM day_scene_overrides WHERE revoked_utc_ms IS NULL AND anchor_json LIKE ?', ['%$cardId%'])) {
    final anchor = (jsonDecode(o['anchor_json'] as String) as List).cast<Map>();
    var changed = false;
    final next = [
      for (final e in anchor)
        () {
          if (e['card_id'] != cardId || e['card_revision'] != oldRevision || e['text'] is! String || (e['text'] as String).isEmpty) return e;
          final a = move(TextAnchor(e['span_start'] as int, e['span_end'] as int, e['text'] as String, (e['before'] ?? '') as String, (e['after'] ?? '') as String));
          if (a == null) return e; // 搬不了：保留整条旧锚点，下次从同一版本再试不到也不改
          changed = true;
          return {...e, 'card_revision': newRevision, 'span_start': a.start, 'span_end': a.end, 'text': a.text, 'before': a.before, 'after': a.after};
        }(),
    ];
    if (changed) await s.x('UPDATE day_scene_overrides SET anchor_json=? WHERE id=?', [jsonEncode(next), o['id']]);
  }
}

/// 改输入时间跨到别的日子：本卡在旧日子条目里的来源标失效。
Future<void> staleDayScenesForMove(Store s, String cardId, String fromDate) => s.x(
    "UPDATE day_scene_sources SET state='stale' WHERE card_id=? AND scene_id IN (SELECT id FROM day_scenes WHERE logical_date=?)", [cardId, fromDate]);

/// 彻底删除：来源随卡片级联删除；锚点里本卡的原文清空（只留卡片与位置）；全部锚点都在本卡上的修改标 orphaned。
Future<void> forgetCardInDayScenes(Store s, String cardId) async {
  for (final o in await s.q('SELECT id, anchor_json FROM day_scene_overrides WHERE anchor_json LIKE ?', ['%$cardId%'])) {
    final anchor = (jsonDecode(o['anchor_json'] as String) as List).cast<Map>();
    if (!anchor.any((e) => e['card_id'] == cardId)) continue;
    final next = [for (final e in anchor) e['card_id'] == cardId ? {...e, 'text': '', 'before': '', 'after': ''} : e];
    final orphaned = anchor.every((e) => e['card_id'] == cardId);
    await s.x('UPDATE day_scene_overrides SET anchor_json=?${orphaned ? ", remap_state='orphaned'" : ''} WHERE id=?', [jsonEncode(next), o['id']]);
  }
}

/// gone 满 90 天、没有未撤销人工修改的条目：先删它上面已撤销的修改，再删条目（来源、人物随之删除）。返回删掉的条数。
Future<int> purgeGoneDayScenes(Store s) => s.tx(() async {
      final ids = [
        for (final r in await s.q(
            "SELECT id FROM day_scenes d WHERE state='gone' AND gone_since_utc_ms <= ? "
            'AND NOT EXISTS (SELECT 1 FROM day_scene_overrides o WHERE o.scene_id = d.id AND o.revoked_utc_ms IS NULL)', [s.now - goneRetentionMs]))
          r['id'] as String,
      ];
      if (ids.isEmpty) return 0;
      final marks = List.filled(ids.length, '?').join(',');
      await s.x('DELETE FROM day_scene_overrides WHERE scene_id IN ($marks)', ids);
      await s.x('DELETE FROM day_scenes WHERE id IN ($marks)', ids);
      return ids.length;
    });
