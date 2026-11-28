import 'dart:convert';

import '../../../../base/src/clock.dart';
import '../domain/progress.dart';
import '../../../../base/src/logical_day.dart';
import '../../../../infra/src/db/store.dart';
import '../pipeline/thread_context.dart';

/// 必须在删除卡片/事件前收集，包含人工层和历史证据，不能只依赖即将级联删除的 links。
Future<Set<String>> threadIdsForCard(Store s, String cardId) async => {
  for (final r in await s.q('SELECT thread_id FROM user_overrides WHERE card_id=? AND thread_id IS NOT NULL '
      'UNION SELECT l.thread_id FROM thread_event_links l JOIN events e ON e.event_key=l.event_key WHERE e.card_id=? '
      'UNION SELECT h.thread_id FROM thread_status_history h JOIN event_identities i ON i.event_key=h.evidence_event_key WHERE i.card_id=?',
      [cardId, cardId, cardId])) r['thread_id'] as String,
};

/// 人工覆盖按 event_key + thread_id 折叠；文字改变后的 needs_review 不自动套用。
Future<Set<String>> rebuildThreadLinks(Store s, String cardId) async {
  final affected = await threadIdsForCard(s, cardId);
  await s.x('DELETE FROM thread_event_links WHERE event_key IN (SELECT event_key FROM events WHERE card_id=?)', [cardId]);
  final context = await readThreadContext(s, cardId);
  final automatic = <Row>[];
  if (context != null) {
    // 优先当前上下文（也支持撤销回到旧上下文）；等待重判时保留同来源已提交观察。
    // 归档只过滤已归档的目标，不抹掉其它事件线的已发布结果；来源 run 换掉则绝不沿用。
    final outputs = await s.q('SELECT payload_json FROM thread_resolution_outputs WHERE card_id=? AND source_run_id=? ORDER BY (context_hash=?) DESC,created_utc_ms DESC,rowid DESC LIMIT 1',
        [cardId, context.runId, context.hash]);
    if (outputs.isNotEmpty) automatic.addAll(((jsonDecode(outputs.single['payload_json'] as String) as Map)['links'] as List).cast<Map>().map((m) => m.cast<String,Object?>()));
  }
  final rows = await s.q('SELECT o.* FROM user_overrides o JOIN threads t ON t.id=o.thread_id JOIN events e ON e.event_key=o.event_key '
      'JOIN cards c ON c.id=e.card_id WHERE o.card_id=? AND o.target_kind=\'thread_link\' AND o.revoked_utc_ms IS NULL '
      "AND o.remap_state IN ('ok','remapped') AND t.archived_utc_ms IS NULL AND c.deleted_utc_ms IS NULL AND e.source_revision=c.revision ORDER BY o.created_utc_ms,o.id", [cardId]);
  final links = <(String, String), Map<String, Object?>>{};
  final manualPairs = {for (final r in rows) (r['event_key'] as String, r['thread_id'] as String)};
  final rejected = await rejectedThreadLinks(s);
  final candidates = {for (final t in context?.candidates ?? const []) t.id};
  final currentEvents = {for (final e in context?.events ?? const <Row>[]) e['event_key']};
  for (final a in automatic) {
    final key = (a['event_key'] as String, a['thread_id'] as String);
    if (!currentEvents.contains(key.$1) || !candidates.contains(key.$2) || rejected.contains('${key.$2}|${key.$1}') || (a['via']=='manual' && !manualPairs.contains(key))) continue;
    links[key] = {...a, 'is_key': false};
  }
  for (final o in rows) {
    final key = (o['event_key'] as String, o['thread_id'] as String);
    affected.add(key.$2);
    final fields = links.putIfAbsent(key, () => {'state': 'rejected', 'via': 'manual', 'is_key': false});
    if (o['operation'] == 'delete') {
      fields['state'] = 'rejected';
    } else if (o['operation'] == 'set') {
      final value = (jsonDecode(o['value_json'] as String) as Map).cast<String, Object?>();
      fields.addAll(value);
      if (value.containsKey('state')) { fields['via']='manual'; fields['user_verified']=1; }
      if (fields['state'] == 'linked') {
        // 唯一 linked 约束：同一事件的最后一次手动归入优先。
        for (final previous in links.entries) {
          if (previous.key.$1 == key.$1 && previous.key != key) previous.value['state'] = 'rejected';
        }
      }
    }
  }
  final generated = <String>{};
  for (final entry in links.entries) {
    final f = entry.value;
    final raw = f['kind_raw'] ?? f['kind'] ?? 'mention', confidence = (f['kind_confidence'] as num?)?.toDouble() ?? (f['kind'] != null ? 1.0 : 0.0);
    final effective = f['kind'] ?? (raw == 'progress' && confidence >= .5 ? 'progress' : 'mention');
    if (f['kind'] == null && raw == 'unrelated' && confidence >= .5 && f['via'] != 'manual') f['state'] = 'rejected';
    await s.x('INSERT INTO thread_event_links (id, thread_id, event_key, state, via, model_choice_p, kind_raw, kind_p, kind_confidence, kind_effective, is_key, user_verified) '
        'VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)',
        [s.newId(), entry.key.$2, entry.key.$1, f['state'], f['via'], f['model_choice_p'], raw, f['kind_p'], confidence, effective,
          f['is_key'] == true || f['is_key'] == 1 ? 1 : 0, f['user_verified'] ?? (f['via'] == 'manual' ? 1 : 0)]);
    affected.add(entry.key.$2);
    final thread = (await s.q('SELECT status FROM threads WHERE id=?', [entry.key.$2])).single;
    if (f['kind']==null && raw=='status_change' && const {'linked','possible'}.contains(f['state']) &&
        const {'paused','ended'}.contains(f['target_status']) && thread['status']!='ended') {
      final dedupe = 'status:${entry.key.$2}:${entry.key.$1}';
      generated.add(dedupe);
      await _statusPending(s, context!, dedupe, entry.key.$2, entry.key.$1, f);
    }
  }
  for (final p in await s.q("SELECT id,dedupe_key FROM pending_confirmations WHERE card_id=? AND kind='status_change' AND state='open'", [cardId])) {
    if (!generated.contains(p['dedupe_key'])) await s.x("UPDATE pending_confirmations SET state='expired',resolved_utc_ms=? WHERE id=?", [s.now,p['id']]);
  }
  return affected;
}

/// payload 供 UI 展示与确认守卫：threadId、eventKey、targetStatus、probability、cardId、sourceRunId。
Future<void> _statusPending(Store s, ThreadContext context, String dedupe, String thread, String event, Row fields) async {
  final old = await s.q('SELECT * FROM pending_confirmations WHERE dedupe_key=?', [dedupe]);
  if (old.isNotEmpty && !const {'open','expired'}.contains(old.single['state'])) return;
  final payload = jsonEncode({'threadId':thread,'eventKey':event,'targetStatus':fields['target_status'], 'probability':fields['status_probability'],
    'cardId':context.cardId,'sourceRunId':context.runId});
  if (old.isEmpty) {
    await s.x("INSERT INTO pending_confirmations (id,kind,dedupe_key,card_id,card_revision,generation,thread_id,payload_json,state,created_utc_ms) "
        "VALUES (?,'status_change',?,?,?,?,?,?,'open',?)", [s.newId(),dedupe,context.cardId,context.card['revision'],context.card['analysis_generation'],thread,payload,s.now]);
  } else {
    await s.x("UPDATE pending_confirmations SET state='open',resolved_utc_ms=NULL,card_revision=?,generation=?,payload_json=? WHERE id=?",
        [context.card['revision'],context.card['analysis_generation'],payload,old.single['id']]);
  }
}

/// 展示统计和状态评估共用的数据口径：排除软删除、旧 revision、归档事件线。
Future<List<ThreadProgress>> readThreadProgress(Store s, String threadId) async {
  final result = <ThreadProgress>[];
  for (final r in await s.q('SELECT l.state, l.kind_effective, e.*, c.input_utc_ms, c.input_tz, c.record_date, c.day_boundary_min '
      'FROM thread_event_links l JOIN events e ON e.event_key=l.event_key JOIN cards c ON c.id=e.card_id JOIN threads t ON t.id=l.thread_id '
      'WHERE l.thread_id=? AND t.archived_utc_ms IS NULL AND c.deleted_utc_ms IS NULL AND e.source_revision=c.revision', [threadId])) {
    final at = effectiveProgressTime(state: r['state'] as String, kind: r['kind_effective'] as String, tense: r['tense'] as String,
        occursStatus: r['occurs_status'] as String, occursStartUtcMs: r['occurs_start_utc_ms'] as int?, inputUtcMs: r['input_utc_ms'] as int, clock: s.clock);
    if (at == null) continue;
    final day = r['occurrence_date'] as String? ?? logicalDate(utcMsToWall(r['input_tz'] as String, at), r['day_boundary_min'] as int).toIso8601String().substring(0, 10);
    result.add(ThreadProgress(r['card_id'] as String, r['event_key'] as String, at, day));
  }
  return result;
}

Future<String> appendThreadStatus(Store s, String threadId, String status, {required String source, required String reason,
    int? effectiveUtcMs, String? evidenceEventKey}) async {
  final id = s.newId();
  await s.x('INSERT INTO thread_status_history (id, thread_id, status, effective_utc_ms, recorded_utc_ms, source, reason, evidence_event_key) VALUES (?, ?, ?, ?, ?, ?, ?, ?)',
      [id, threadId, status, effectiveUtcMs ?? s.now, s.now, source, reason, evidenceEventKey]);
  return id;
}

/// 只追加历史：删除/纠正使恢复证据失效时，跳过失效恢复，追加 correction 修正缓存。
Future<void> recomputeThreads(Store s, Iterable<String> threadIds,
    {bool correction = false, bool recordCorrection = false, bool restoringCard = false}) async {
  final checkinSetting = await s.q("SELECT value_json FROM settings WHERE name='thread_checkin'");
  final checkinsEnabled = checkinSetting.isEmpty || jsonDecode(checkinSetting.single['value_json'] as String) != false;
  for (final threadId in threadIds.toSet().toList()..sort()) {
    final threads = await s.q('SELECT * FROM threads WHERE id=?', [threadId]);
    if (threads.isEmpty) continue;
    final thread = threads.single;
    if (thread['archived_utc_ms'] != null) {
      await _expireCheckins(s, threadId);
      continue;
    }
    final progress = await readThreadProgress(s, threadId), points = cardProgress(progress);
    final history = await s.q('SELECT * FROM thread_status_history WHERE thread_id=? ORDER BY effective_utc_ms, recorded_utc_ms, rowid', [threadId]);
    var state = 'active', effective = thread['created_utc_ms'] as int;
    int? userActive;
    String? episode;
    bool freshAt(int at) => evaluateThreadState(status: 'active', effectiveUtcMs: effective, createdUtcMs: thread['created_utc_ms'] as int,
        userActiveUtcMs: userActive, progress: points.where((p) => p.utcMs <= at).toList(), clock: FakeClock(at)) == 'active';
    bool correctedStale() => history.any((h) => h['id'] == episode && h['reason'] == 'correction');
    for (final h in history) {
      if ((h['effective_utc_ms'] as int) > s.now) continue;
      final status = h['status'] as String;
      if (h['source'] == 'user' || h['source'] == 'diary_explicit') {
        if (status == 'no_followup' && state != 'no_followup') {
          // 撤销回答追加 correction，但重开原 episode 的待确认行（06 §6.4 例外）。
          if (h['reason'] != 'correction' || episode == null) episode = h['id'] as String;
        }
        state = status;
        effective = h['effective_utc_ms'] as int;
        if (status == 'active' && h['source'] == 'user' && h['reason'] != 'start') userActive = effective;
      } else if (status == 'no_followup' && state == 'active') {
        state = status;
        effective = h['effective_utc_ms'] as int;
        episode = h['id'] as String;
      } else if (status == 'active' && const {'paused', 'no_followup'}.contains(state)) {
        // 恢复原卡或撤销恢复既有进展是在纠正 stale，不是普通回填；仍要求恢复证据在当时有效。
        final restores = state == 'no_followup' && correctedStale() && h['reason'] == 'correction' && freshAt(h['effective_utc_ms'] as int);
        final evidence = progress.where((p) => p.eventKey == h['evidence_event_key'] && (p.utcMs > effective || restores));
        if (evidence.isNotEmpty) {
          state = 'active';
          effective = h['effective_utc_ms'] as int;
        }
      }
    }
    final restores = restoringCard && state == 'no_followup' && correctedStale() && points.isNotEmpty && freshAt(s.now);
    final target = restores ? 'active' : evaluateThreadState(status: state, effectiveUtcMs: effective, createdUtcMs: thread['created_utc_ms'] as int,
        userActiveUtcMs: userActive, progress: points, clock: s.clock);
    if (target != state || target != thread['status'] || recordCorrection) {
      final evidence = target == 'active' && points.isNotEmpty ? points.last.eventKey : null;
      final id = await appendThreadStatus(s, threadId, target, source: 'system',
          reason: correction ? 'correction' : target == 'active' ? 'resume' : 'stale', evidenceEventKey: evidence);
      if (target == 'no_followup' && state != 'no_followup') episode = id;
    }
    final started = points.isEmpty ? thread['created_utc_ms'] as int : points.first.utcMs;
    await s.x('UPDATE threads SET status=?, started_utc_ms=? WHERE id=?', [target, started, threadId]);
    if (target=='ended') await s.x("UPDATE pending_confirmations SET state='expired',resolved_utc_ms=? WHERE thread_id=? AND kind='status_change' AND state='open'",[s.now,threadId]);
    if (target != 'no_followup' || episode == null || thread['remind_exempt'] == 1 || !checkinsEnabled) {
      await _expireCheckins(s, threadId);
      continue;
    }
    final dedupe = 'checkin:$threadId:$episode';
    await _expireCheckins(s, threadId, except: dedupe);
    final existing = await s.q('SELECT * FROM pending_confirmations WHERE dedupe_key=?', [dedupe]);
    if (existing.isNotEmpty && !const {'open', 'expired'}.contains(existing.single['state'])) continue;
    /// check-in payload：thread_id、title、status_history_id、last_progress_utc_ms、progress_count（卡级）、median_interval_days、stale_after_days。
    final payload = jsonEncode({'thread_id': threadId, 'title': thread['title'], 'status_history_id': episode,
      'last_progress_utc_ms': points.isEmpty ? null : points.last.utcMs, 'progress_count': points.length,
      'median_interval_days': medianInterval(points), 'stale_after_days': staleAfterDays(points)});
    if (existing.isEmpty) {
      await s.x("INSERT INTO pending_confirmations (id, kind, dedupe_key, thread_id, payload_json, state, created_utc_ms) VALUES (?, 'checkin', ?, ?, ?, 'open', ?)",
          [s.newId(), dedupe, threadId, payload, s.now]);
    } else if (existing.single['state'] != 'open' || existing.single['payload_json'] != payload) {
      await s.x("UPDATE pending_confirmations SET state='open', resolved_utc_ms=NULL, payload_json=? WHERE id=?", [payload, existing.single['id']]);
    }
  }
}

Future<void> _expireCheckins(Store s, String threadId, {String? except}) => s.x(
    "UPDATE pending_confirmations SET state='expired', resolved_utc_ms=? WHERE thread_id=? AND kind='checkin' AND state='open' AND (? IS NULL OR dedupe_key<>?)",
    [s.now, threadId, except, except]);

/// App 启动/回前台入口；默认沿用当前 App 的上海时区，日界线读设置。命令同步评估不受按日节流限制。
Future<void> evaluateThreads(Store s, {String tzName = 'Asia/Shanghai'}) => s.tx(() async {
  final settings = await s.q("SELECT value_json FROM settings WHERE name='day_boundary_min'");
  final boundary = settings.isEmpty ? 240 : jsonDecode(settings.single['value_json'] as String) as int;
  final day = logicalDate(utcMsToWall(tzName, s.now), boundary).toIso8601String().substring(0, 10);
  final value = jsonEncode({'day': day, 'tz': tzName, 'boundary': boundary});
  final old = await s.q("SELECT value_json FROM settings WHERE name='threads_evaluated_day'");
  if (old.isNotEmpty && old.single['value_json'] == value) return;
  await recomputeThreads(s, (await s.q('SELECT id FROM threads WHERE archived_utc_ms IS NULL')).map((t) => t['id'] as String));
  await s.x("INSERT INTO settings (name, value_json) VALUES ('threads_evaluated_day', ?) ON CONFLICT(name) DO UPDATE SET value_json=excluded.value_json", [value]);
});
