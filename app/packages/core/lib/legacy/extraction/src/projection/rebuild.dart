// 按卡重建投影（06 §1 逐表矩阵、I-1、I-2）：事件身份、events、时间、人物提及与待确认。
// 只在调用方的事务里调用；任何一步抛错由事务整笔回滚。
import 'dart:convert';

import '../domain/identity_matching.dart';
import '../../../../base/src/text/text_mapping.dart';
import '../../../../base/src/logical_day.dart';
import '../domain/time_rules.dart';
import '../../../../infra/src/db/store.dart';
import 'facts.dart';
import '../../../../people/src/projection/people.dart';
import 'temporal.dart';
import '../../../threads/src/projection/threads.dart';
import 'people_mentions.dart';
import 'person_input_from_extract.dart';
import 'segmentation.dart';

/// 清空该卡的投影并由 原文 + 当前轮次输出 + 身份层 + 人工层 重算。重复执行结果相同。
/// 当前轮次的 revision 落后（编辑后新轮次未发布）→ 保留旧投影。
/// generation 落后仍用当前轮次观察 + 最新人工层重建，待确认采用卡片当前代际（06 §6.1）。
/// 返回 S5 是否成功；只有发布允许可选阶段失败后提交必需投影，人工命令仍整笔回滚。
Future<bool> rebuildProjection(
  Store s,
  String cardId, {
  bool allowPartial = false,
  bool threadCorrection = true,
}) async {
  final c = (await s.q('SELECT * FROM cards WHERE id=?', [cardId])).single;
  if (c['deleted_utc_ms'] != null) return true; // 删除保留旧投影，不能重新打开其待确认
  final runId = c['current_run_id'] as String?;
  if (runId == null) return true;
  final run = (await s.q('SELECT card_revision FROM analysis_runs WHERE id=?', [
    runId,
  ])).single;
  if (run['card_revision'] != c['revision']) return true;
  final affectedThreads = await threadIdsForCard(s, cardId);
  final text = c['content'] as String, rev = c['revision'] as int;
  Future<Map> stage(String name) async => jsonDecode(
    (await s.q(
          'SELECT payload_json FROM run_outputs WHERE run_id=? AND stage=?',
          [runId, name],
        )).single['payload_json']
        as String,
  ) as Map;
  final layout = await effectiveSegmentation(
    s,
    c,
    await stage('extract'),
    await stage('time'),
  );
  final o = layout.extract, time = layout.time, spans = layout.spans;
  for (final (kind, start, end) in layout.reviewRanges) {
    // 事实没有唯一原文归属时，相关旧事件上的人工事实覆盖一并待复核；撤销由命令快照恢复。
    await s.x(
      "UPDATE user_overrides SET remap_state='needs_review' WHERE card_id=? AND target_kind=? AND revoked_utc_ms IS NULL "
      "AND remap_state IN ('ok','remapped') AND event_key IN (SELECT event_key FROM event_identities WHERE card_id=? AND anchor_start<? AND anchor_end>?)",
      [cardId, kind, cardId, end, start],
    );
  }

  // ---- 事件身份（06 §2.2）----
  final ids = await s.q(
    "SELECT event_key, anchor_start, anchor_end, anchor_text FROM event_identities WHERE card_id=? AND state='active'",
    [cardId],
  );
  final m = layout.keys == null
      ? matchIdentities([
          for (final r in ids)
            IdentityAnchor(
              r['event_key'] as String,
              r['anchor_start'] as int,
              r['anchor_end'] as int,
            ),
        ], spans)
      : IdentityMatch(layout.keys!, {
          for (final r in ids)
            if (!layout.keys!.contains(r['event_key']))
              r['event_key'] as String,
        }, {});
  final existingKeys = {
    for (final r in await s.q(
      'SELECT event_key FROM event_identities WHERE card_id=?',
      [cardId],
    ))
      r['event_key'] as String,
  };
  final oldText = {
    for (final r in ids) r['event_key'] as String: r['anchor_text'] as String,
  };
  // 整件事级覆盖进 needs_review：身份退役、归属有歧义、或沿用但段的范围/文字变了（拆分的一半）
  final review = {...m.retired, ...m.ambiguous};
  final keys = <String>[];
  for (var i = 0; i < spans.length; i++) {
    final a = TextAnchor.at(text, spans[i].$1, spans[i].$2);
    var key = m.keyOfSegment[i];
    if (key == null || !existingKeys.contains(key)) {
      key ??= s.newId();
      await s.x(
        "INSERT INTO event_identities (event_key, card_id, anchor_revision, anchor_start, anchor_end, anchor_text, anchor_before, anchor_after, state, created_utc_ms) "
        "VALUES (?, ?, ?, ?, ?, ?, ?, ?, 'active', ?)",
        [key, cardId, rev, a.start, a.end, a.text, a.before, a.after, s.now],
      );
    } else {
      if (layout.keys == null && oldText[key] != a.text) review.add(key);
      await s.x(
        "UPDATE event_identities SET state='active', anchor_revision=?, anchor_start=?, anchor_end=?, anchor_text=?, anchor_before=?, anchor_after=? WHERE event_key=?",
        [rev, a.start, a.end, a.text, a.before, a.after, key],
      );
    }
    keys.add(key);
  }
  for (final k in m.retired) {
    await s.x("UPDATE event_identities SET state='retired' WHERE event_key=?", [
      k,
    ]);
  }
  // 编辑时整段被删而退役的身份（commands/cards.dart）不在本次匹配里，一并处理：凡是身份已不是 active 的，整件事级覆盖都进 needs_review
  await s.x(
    "UPDATE user_overrides SET remap_state='needs_review' WHERE card_id=?1 AND revoked_utc_ms IS NULL AND remap_state IN ('ok','remapped') "
    "AND target_kind IN ('event_time','event_tense','event_summary','thread_link') "
    "AND event_key IN (SELECT event_key FROM event_identities WHERE card_id=?1 AND state<>'active')",
    [cardId],
  );
  for (final k in review) {
    await s.x(
      "UPDATE user_overrides SET remap_state='needs_review' WHERE card_id=? AND event_key=? AND revoked_utc_ms IS NULL "
      "AND remap_state IN ('ok','remapped') AND target_kind IN ('event_time','event_tense','event_summary','thread_link')",
      [cardId, k],
    );
  }

  // ---- 清空（06 §1 矩阵）----
  await s.x('DELETE FROM events WHERE card_id=?', [
    cardId,
  ]); // 级联：提及、时间、事件线链接、来源于这些事件的大事与关系
  await s.x(
    'DELETE FROM milestones WHERE fact_key IN (SELECT fact_key FROM fact_identities WHERE card_id=?)',
    [cardId],
  ); // 手动新增的大事不随事件级联

  // ---- 事件与时间：只读 S3 的阶段输出，不重新解析（规则升级后旧轮次的结果不变）----
  final times = {
    for (final t in (time['events'] as List).cast<Map>())
      t['segment'] as int: t,
  };
  final userTimes = <String, Map>{},
      userTenses = <String, String>{},
      userSummaries = <String, String>{};
  for (final override in await s.q(
    "SELECT event_key, target_kind, value_json FROM user_overrides WHERE card_id=? AND target_kind IN ('event_time','event_tense','event_summary') "
    "AND operation='set' AND revoked_utc_ms IS NULL AND remap_state IN ('ok','remapped') ORDER BY created_utc_ms,id",
    [cardId],
  )) {
    final fields = jsonDecode(override['value_json'] as String) as Map,
        key = override['event_key'] as String;
    if (override['target_kind'] == 'event_time') {
      userTimes[key] = fields;
    }
    if (override['target_kind'] == 'event_tense' && fields['tense'] is String) {
      userTenses[key] = fields['tense'] as String;
    }
    if (override['target_kind'] == 'event_summary' &&
        fields['summary'] is String) {
      userSummaries[key] = fields['summary'] as String;
    }
  }
  for (final ev in (o['events'] as List).cast<Map>()) {
    final i = ev['segment'] as int, key = keys[i], t = times[i];
    if (t == null) {
      throw StateError(
        'run $runId：time 阶段输出缺少第 $i 段（与 extract 输出不一致）',
      ); // 抛错让发布回滚
    }
    final effective = Map<String, Object?>.from(t),
        tense = userTenses[key] ?? ev['tense'] as String;
    final userTime = userTimes[key], tz = c['input_tz'] as String;
    if (userTime != null) {
      final precision = userTime['precision'] == 'part_of_day'
          ? Precision.partOfDay
          : Precision.values.byName(userTime['precision'] as String);
      final result = explicitTime(
        DateTime.parse('${userTime['date']}T00:00:00Z'),
        precision,
        startMin: userTime['start_min'] as int?,
        endMin: userTime['end_min'] as int?,
      );
      final ctx = TimeContext(
        utcMsToWall(tz, c['input_utc_ms'] as int),
        tzName: tz,
        boundaryMin: c['day_boundary_min'] as int,
        tense: Tense.values.byName(tense),
      );
      final occ = occurrenceDate(result, ctx);
      effective.addAll({
        'occurs_start_utc_ms': wallToUtcMs(tz, result.span!.start),
        'occurs_end_utc_ms': wallToUtcMs(tz, result.span!.end),
        'occurs_status': 'resolved',
        'occurs_source': 'user',
        'occurs_precision': userTime['precision'],
        'occurrence_date': occ?.toIso8601String().substring(0, 10),
      });
    }
    if (userTime != null || userTenses.containsKey(key)) {
      final start = effective['occurs_start_utc_ms'] as int?;
      effective['planned_for_date'] =
          tense == 'planned' &&
              effective['occurs_status'] == 'resolved' &&
              start != null
          ? utcMsToWall(tz, start).toIso8601String().substring(0, 10)
          : null;
    }
    final segStart = spans[i].$1;
    await s.x(
      "INSERT INTO events (event_key, card_id, source_revision, source_run_id, ordinal, span_start, span_end, summary, tense, self_project_hint, "
      "occurs_start_utc_ms, occurs_end_utc_ms, occurs_precision, occurs_status, occurs_source, occurrence_date, planned_for_date, sort_utc_ms) "
      "VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)",
      [
        key,
        cardId,
        rev,
        runId,
        i,
        segStart,
        spans[i].$2,
        userSummaries[key] ?? ev['summary'],
        tense,
        ev['self_project_hint'],
        effective['occurs_start_utc_ms'],
        effective['occurs_end_utc_ms'],
        effective['occurs_precision'],
        effective['occurs_status'],
        effective['occurs_source'],
        effective['occurrence_date'],
        effective['planned_for_date'],
        effective['occurs_start_utc_ms'] ?? c['input_utc_ms'],
      ],
    );
    for (final m in (t['mentions'] as List).cast<Map>()) {
      if (m['target'] != 'event' && m['target'] != 'other') {
        continue; // 指向大事的留在阶段输出里，S-F 建立事实身份后再投影
      }
      await projectTemporalMention(
        s,
        key,
        segStart,
        m,
        time['rules_version'] as String,
      );
    }
  }
  final resolved = <String, ({String? personId, String pendingKey})>{};
  await rebuildPeople(s, c, cardPersonInputFromExtract(o), keys, spans, resolvedRefs: resolved);
  await writeMentionsFromCardPeople(s, cardId); // 事实、事件线随后还读 mentions
  var complete = true;
  try {
    // Drift 嵌套事务使用 savepoint；S5 中途失败时连其身份/时间子行一并回滚，不留半份事实。
    await s.tx(() => rebuildFacts(s, c, o, time, keys, spans, resolved));
  } catch (_) {
    if (!allowPartial) rethrow;
    complete = false;
  }
  await s.x('UPDATE cards SET projection_revision=? WHERE id=?', [rev, cardId]);
  affectedThreads.addAll(await rebuildThreadLinks(s, cardId));
  await recomputeThreads(s, affectedThreads, correction: threadCorrection);
  return complete;
}
