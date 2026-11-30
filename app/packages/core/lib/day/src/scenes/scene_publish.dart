// 全天整理 v2 的发布（docs/day-layer-plan.md §4.2、§4.6，D3d）：把校验过的整理结果写进条目表，按来源继承旧条目的 id。
// 输入是 checkDaySummary 的输出（cards、clauses、people 与各类条目，形状同 v1）；others 组只在 [refreshOthers] 时刷新。
// 只在调用方的事务里调用；发布重核（租约、指纹、出处版本）由调用方先做，不符就不调用。
import 'dart:convert';

import '../../../infra/src/db/store.dart';
import 'scene_identity.dart';

const _kinds = {'timeline': 'timeline', 'backstory': 'backstory', 'plans': 'plan', 'reflections': 'reflection', 'others': 'others'};

typedef _Fresh = ({String kind, int ordinal, String title, Map<String, Object?> time, List<SceneSpan> sources, List<(List<Object?>, String)> people});

/// 发布一次，返回发布 id。[items]：整理结果；[sourceHash] 是快照指纹。
Future<String> publishDayScenes(Store s, String date, Map<String, Object?> items,
    {required String sourceHash, String? model, String? jobId, bool refreshOthers = true}) async {
  final cards = ((items['cards'] as Map?) ?? const {}).cast<String, Object?>();
  final clauses = ((items['clauses'] as Map?) ?? const {}).cast<String, Object?>();
  final people = ((items['people'] as Map?) ?? const {}).cast<String, Object?>();
  final revisions = {for (final c in cards.values) (c as Map)['id'] as String: c['rev'] as int};

  List<SceneSpan> spansOf(Object? sources) {
    final out = <SceneSpan>[];
    for (final id in (sources as List? ?? const []).cast<String>()) {
      final c = clauses[id];
      if (c is! List) continue;
      final card = (cards[c[0]] as Map?)?['id'];
      if (card is String) out.add((card: card, start: c[1] as int, end: c[2] as int));
    }
    return [for (final e in mergeSpans(out).entries) for (final (a, b) in e.value) (card: e.key, start: a, end: b)];
  }

  final fresh = <_Fresh>[];
  for (final MapEntry(key: group, value: kind) in _kinds.entries) {
    if (kind == 'others' && !refreshOthers) continue;
    for (final (i, it) in ((items[group] as List?) ?? const []).cast<Map>().indexed) {
      fresh.add((
        kind: kind, ordinal: i, title: it['title'] as String,
        time: {for (final k in const ['slot', 'slot_basis', 'time', 'time_text']) if (it[k] != null) k: it[k]},
        sources: spansOf(it['sources']),
        people: [
          for (final p in (it['people'] as List? ?? const []).cast<Map>())
            if ((people[p['person']] as Map?)?['refs'] case final List refs when refs.isNotEmpty) (refs, p['role'] as String),
        ],
      ));
    }
  }

  // 旧条目：这一天全部（others 不刷新时不动 others 组）；来源分有效 / 失效；是否有未撤销的人工修改
  final oldRows = [
    for (final r in await s.q('SELECT * FROM day_scenes WHERE logical_date=? ORDER BY id', [date]))
      if (refreshOthers || r['kind'] != 'others') r,
  ];
  final oldSources = <String, List<Row>>{};
  for (final r in await s.q('SELECT x.* FROM day_scene_sources x JOIN day_scenes d ON d.id = x.scene_id WHERE d.logical_date=?', [date])) {
    oldSources.putIfAbsent(r['scene_id'] as String, () => []).add(r);
  }
  final edited = {for (final r in await s.q('SELECT DISTINCT scene_id FROM day_scene_overrides WHERE logical_date=? AND revoked_utc_ms IS NULL', [date])) r['scene_id'] as String};
  SceneSpan span(Row x) => (card: x['card_id'] as String, start: x['span_start'] as int, end: x['span_end'] as int);
  final old = [
    for (final r in oldRows)
      OldScene(r['id'] as String, r['kind'] as String, active: r['state'] == 'active',
          sources: [for (final x in oldSources[r['id']] ?? const <Row>[]) if (x['state'] == 'ok') span(x)],
          staleSources: [for (final x in oldSources[r['id']] ?? const <Row>[]) if (x['state'] != 'ok') span(x)],
          hasOverrides: edited.contains(r['id'])),
  ];
  final match = matchScenes(old, [for (final f in fresh) NewScene(f.kind, f.sources)]);

  final publish = s.newId();
  await s.x('INSERT INTO day_publishes (id,logical_date,format,source_hash,model,job_id,card_revisions_json,warnings_json,published_utc_ms) VALUES (?,?,2,?,?,?,?,?,?)',
      [publish, date, sourceHash, model, jobId, jsonEncode(revisions), jsonEncode(items['warnings'] ?? const []), s.now]);
  final written = <String, List<SceneSpan>>{};
  for (final (i, f) in fresh.indexed) {
    final inherited = match.inherited[i], id = inherited ?? s.newId();
    if (inherited != null) {
      await s.x("UPDATE day_scenes SET ordinal=?, title=?, time_json=?, revision=revision+1, publish_id=?, state='active', gone_since_utc_ms=NULL WHERE id=?",
          [f.ordinal, f.title, jsonEncode(f.time), publish, id]);
      await s.x('DELETE FROM day_scene_sources WHERE scene_id=?', [id]);
      await s.x('DELETE FROM day_scene_people WHERE scene_id=?', [id]);
    } else {
      await s.x("INSERT INTO day_scenes (id,logical_date,kind,ordinal,title,time_json,publish_id,state) VALUES (?,?,?,?,?,?,?,'active')",
          [id, date, f.kind, f.ordinal, f.title, jsonEncode(f.time), publish]);
    }
    for (final x in f.sources) {
      await s.x('INSERT INTO day_scene_sources (scene_id,card_id,card_revision,span_start,span_end) VALUES (?,?,?,?,?)', [id, x.card, revisions[x.card], x.start, x.end]);
    }
    for (final (k, (refs, role)) in f.people.indexed) {
      await s.x('INSERT INTO day_scene_people (scene_id,ordinal,refs_json,role) VALUES (?,?,?,?)', [id, k, jsonEncode(refs), role]);
    }
    written[id] = f.sources;
  }
  if (match.gone.isNotEmpty) {
    await s.x("UPDATE day_scenes SET state='gone', gone_since_utc_ms=? WHERE id IN (${List.filled(match.gone.length, '?').join(',')}) AND state='active'",
        [s.now, ...match.gone]);
  }
  if (match.review.isNotEmpty) {
    await s.x("UPDATE day_scene_overrides SET remap_state='needs_review' WHERE scene_id IN (${List.filled(match.review.length, '?').join(',')}) "
        "AND revoked_utc_ms IS NULL AND remap_state='ok'", match.review.toList());
  }
  // 找回的条目：人工修改逐条核对锚点（锚点须是当前版本、原文没被清空），够分才恢复
  for (final id in match.recovered) {
    for (final o in await s.q('SELECT id, anchor_json FROM day_scene_overrides WHERE scene_id=? AND revoked_utc_ms IS NULL', [id])) {
      final anchor = (jsonDecode(o['anchor_json'] as String) as List).cast<Map>();
      final usable = anchor.isNotEmpty && anchor.every((a) => a['text'] is String && (a['text'] as String).isNotEmpty && a['card_revision'] == revisions[a['card_id']]);
      final ok = usable &&
          anchorScore([for (final a in anchor) (card: a['card_id'] as String, start: a['span_start'] as int, end: a['span_end'] as int)], written[id]!) >= protectedThreshold;
      await s.x('UPDATE day_scene_overrides SET remap_state=? WHERE id=?', [ok ? 'ok' : 'needs_review', o['id']]);
    }
  }
  await s.x(
    'INSERT INTO day_summaries(logical_date,items_json,source_hash,run_model,generated_utc_ms) VALUES (?,?,?,?,?) '
    'ON CONFLICT(logical_date) DO UPDATE SET items_json=excluded.items_json,source_hash=excluded.source_hash,run_model=excluded.run_model,generated_utc_ms=excluded.generated_utc_ms',
    [date, jsonEncode({'v': 2, 'publish': publish, 'overview': items['overview'], 'warnings': items['warnings'] ?? const []}), sourceHash, model, s.now],
  );
  return publish;
}

/// 发布重核里的出处版本：快照里每张卡仍是当前版本、未删除。
Future<bool> daySnapshotCurrent(Store s, Map<String, Object?> items) async {
  final cards = ((items['cards'] as Map?) ?? const {}).values.cast<Map>().toList();
  for (final c in cards) {
    final r = await s.q('SELECT revision FROM cards WHERE id=? AND deleted_utc_ms IS NULL', [c['id']]);
    if (r.isEmpty || r.single['revision'] != c['rev']) return false;
  }
  return true;
}
