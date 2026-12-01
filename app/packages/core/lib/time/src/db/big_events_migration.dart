// 旧事件线 → 大事（docs/milestones-plan.md §6、§7.2）：冻结转换器只读旧表、算出要写的大事与卡片关联；
// [migrateThreadsToBigEvents] 在 v11 → v12 里写入并收尾（作业、待确认、设置键、搜索项）。
// 迁移专用、冻结：自己实现折叠，不调用事件线模块的业务函数（那些会在 M3 删掉，且排除归档线）。
import 'dart:convert';

import '../../../base/src/clock.dart';
import '../../../base/src/ids.dart';
import '../../../base/src/logical_day.dart' show logicalDate, utcMsToWall;
import '../../../infra/src/db/database.dart';
import '../../../infra/src/db/store.dart';
import '../domain/presets.dart';

/// v11 → v12：迁入大事与卡片关联，再收尾事件线的残留（§7.2）。升级链整体是一个事务（database.dart），这里直接写库。
Future<void> migrateThreadsToBigEvents(AppDb db, {required int nowUtcMs, IdGen newId = uuidV7}) async {
  final c = await convertThreads(Store(db, FakeClock(nowUtcMs)));
  final ids = {for (final e in c.events) e.legacyId: newId()};
  for (final e in c.events) {
    await db.customStatement(
      'INSERT INTO big_events (id, name, note, status, started_date, ended_date, color_argb, sort_order, legacy_thread_id, '
      'created_utc_ms, updated_utc_ms, deleted_utc_ms) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)',
      [ids[e.legacyId], e.name, e.note, e.status, e.startedDate, e.endedDate, e.color, e.sortOrder, e.legacyId, e.createdUtcMs, nowUtcMs, e.deletedUtcMs],
    );
  }
  for (final l in c.links) {
    await db.customStatement(
      'INSERT INTO card_event_links (card_id, big_event_id, source, state, basis_card_revision, created_utc_ms, updated_utc_ms) '
      "VALUES (?, ?, 'migrated', ?, ?, ?, ?)",
      [l.cardId, ids[l.legacyThreadId], l.state, l.basisCardRevision, nowUtcMs, nowUtcMs],
    );
  }
  // 收尾：作业取消（running 的租约一并清空）、待确认过期、设置键与搜索项删除；共享的 clef 额度与人物设置不动
  await db.customStatement(
      "UPDATE processing_jobs SET state='cancelled', lease_token=NULL, lease_until_utc_ms=NULL, last_error_class='threads_retired', "
      'finished_utc_ms=? '
      "WHERE kind IN ('resolve_threads','evaluate_status','suggest_threads') AND state NOT IN ('done','dead','cancelled')",
      [nowUtcMs]);
  await db.customStatement(
      "UPDATE pending_confirmations SET state='expired', resolved_utc_ms=? "
      "WHERE kind IN ('thread_link','thread_alias_choice','new_thread','status_change','checkin') AND state='open'",
      [nowUtcMs]);
  await db.customStatement("DELETE FROM settings WHERE name IN ('threads_evaluated_day','thread_checkin','thread_prelinks') "
      "OR name GLOB 'thread_cooldown_matches:*' OR name GLOB 'suggestion_keywords:*'");
  await db.customStatement("DELETE FROM search_index WHERE kind='thread'");
  await db.customStatement("DELETE FROM search_dirty WHERE kind='thread'");
}

const legacyDefaultTz = 'Asia/Shanghai'; // 与 App 的 defaultTz、事件线当时用的时区一致
const _maxName = 20, _maxNote = 200, _unnamed = '未命名大事';

/// 迁来的大事按时间块预设分类的颜色顺序轮流分。
final bigEventPalette = [for (final p in timeCategoryPresets) p.argb];

typedef MigratedEvent = ({
  String legacyId, String name, String note, String status, String startedDate, String? endedDate, int color, int sortOrder,
  int createdUtcMs, int? deletedUtcMs,
});
typedef MigratedLink = ({String legacyThreadId, String cardId, String state, int basisCardRevision});

String _ymd(DateTime d) => '${d.year.toString().padLeft(4, '0')}-${d.month.toString().padLeft(2, '0')}-${d.day.toString().padLeft(2, '0')}';
String _day(int utcMs, String tz, int boundaryMin) => _ymd(logicalDate(utcMsToWall(tz, utcMs), boundaryMin));
String _cut(String s, int n) => String.fromCharCodes(s.runes.take(n));

/// 读旧表，算出全部大事与卡片关联。[tz] / 日界线按迁移时的设置（日界线读 settings，缺省 240）。
Future<({List<MigratedEvent> events, List<MigratedLink> links})> convertThreads(Store s, {String tz = legacyDefaultTz}) async {
  final b = await s.q("SELECT value_json FROM settings WHERE name='day_boundary_min'");
  final boundary = b.isEmpty ? 240 : (jsonDecode(b.single['value_json'] as String) as num).toInt();
  final threads = await s.q('SELECT * FROM threads ORDER BY created_utc_ms, id');
  return (events: await _events(s, threads, tz, boundary), links: await _links(s, threads));
}

// ---------------------------------------------------------------- 大事（§6.1）

Future<List<MigratedEvent>> _events(Store s, List<Row> threads, String tz, int boundary) async {
  final taken = {for (final r in await s.q('SELECT name FROM big_events WHERE deleted_utc_ms IS NULL')) r['name'] as String};
  final out = <MigratedEvent>[];
  for (final (i, t) in threads.indexed) {
    final id = t['id'] as String, archived = t['archived_utc_ms'] as int?;
    final title = (t['title'] as String).trim(), base = title.isEmpty ? _unnamed : title;
    var name = _cut(base, _maxName);
    for (var n = 2; taken.contains(name); n++) {
      final suffix = '（$n）';
      name = _cut(base, _maxName - suffix.runes.length) + suffix;
    }
    // 软删的（归档）不占名字：未删大事之间不重名，归档线可以和别的线同名
    if (archived == null) taken.add(name);
    final aliases = <String>{
      for (final a in await s.q('SELECT alias FROM thread_aliases WHERE thread_id=? ORDER BY created_utc_ms, id', [id]))
        if ((a['alias'] as String).trim() case final x when x.isNotEmpty && x != title) x,
    }.toList();
    final summary = ((t['summary'] as String?) ?? '').trim();
    final note = _cut([summary, if (aliases.isNotEmpty) '也叫：${aliases.join('、')}'].where((x) => x.isNotEmpty).join(' '), _maxNote);
    final history = await s.q('SELECT status, effective_utc_ms FROM thread_status_history WHERE thread_id=? '
        'ORDER BY effective_utc_ms, recorded_utc_ms, id', [id]);
    final startMs = (t['started_utc_ms'] as int?) ?? (history.isEmpty ? null : history.first['effective_utc_ms'] as int) ?? t['created_utc_ms'] as int;
    final started = _day(startMs, tz, boundary);
    final status = t['status'] == 'ended' ? 'ended' : 'active';
    String? ended;
    if (status == 'ended') {
      final last = history.lastWhere((h) => h['status'] == 'ended', orElse: () => const <String, Object?>{});
      final d = last.isEmpty ? started : _day(last['effective_utc_ms'] as int, tz, boundary);
      ended = d.compareTo(started) < 0 ? started : d;
    }
    out.add((
      legacyId: id, name: name, note: note, status: status, startedDate: started, endedDate: ended,
      color: bigEventPalette[i % bigEventPalette.length], sortOrder: i, createdUtcMs: t['created_utc_ms'] as int, deletedUtcMs: archived,
    ));
  }
  return out;
}

// ---------------------------------------------------------------- 卡片关联（§6.2）

Future<List<MigratedLink>> _links(Store s, List<Row> threads) async {
  final archivedAt = {for (final t in threads) t['id'] as String: t['archived_utc_ms'] as int?};
  final rules = {
    for (final r in await s.q("SELECT rule_key FROM rejection_rules WHERE kind='thread_link' AND revoked_utc_ms IS NULL")) r['rule_key'] as String,
  };
  final out = <MigratedLink>[];
  // 每张卡最后一次识别的轮次；彻底删除的卡已不在
  for (final c in await s.q('SELECT c.id, c.revision, c.deleted_utc_ms, c.current_run_id, r.card_revision AS run_revision FROM cards c '
      'JOIN analysis_runs r ON r.id = c.current_run_id ORDER BY c.id')) {
    final cardId = c['id'] as String, runId = c['current_run_id'] as String, runRevision = c['run_revision'] as int;
    final trashed = c['deleted_utc_ms'] as int?;
    final events = [
      for (final e in await s.q('SELECT event_key FROM events WHERE card_id=? AND source_run_id=? AND source_revision=? ORDER BY ordinal',
          [cardId, runId, runRevision]))
        e['event_key'] as String,
    ];
    if (events.isEmpty) continue;
    final outputs = <int?, Row?>{}; // 截止时刻 → 那时这一轮次的最后一份解析输出
    final overrides = await s.q("SELECT * FROM user_overrides WHERE card_id=? AND target_kind='thread_link' AND thread_id IS NOT NULL "
        "AND revoked_utc_ms IS NULL AND remap_state IN ('ok','remapped') ORDER BY created_utc_ms, id", [cardId]);
    final projected = {
      for (final l in await s.q("SELECT event_key, thread_id FROM thread_event_links WHERE state='linked' AND event_key IN "
          "(${List.filled(events.length, '?').join(',')})", events))
        (l['event_key'] as String, l['thread_id'] as String),
    };
    for (final t in threads) {
      final threadId = t['id'] as String;
      // 1. 归入：投影里 linked 的就是用户看到的结果（卡片在回收站、改过还没重新识别时投影照样保留）；
      //    线已归档（归档时投影已清掉）或卡片在回收站（之后的重建可能清掉）时，再按最后一次识别冻结重算，两者取并集
      final archived = archivedAt[threadId];
      final linked = events.any((e) => projected.contains((e, threadId))) ||
          ((archived != null || trashed != null) &&
              _foldLinked(await _output(s, outputs, cardId, runId, [archived, trashed].whereType<int>().fold<int?>(null, (a, b) => a == null || b < a ? b : a)),
                  events, overrides, rules, threadId));
      // 2. 移出：只认明确的用户拒绝依据
      final removed = !linked && events.any((e) => _explicitlyRejected(overrides, e, threadId) || rules.contains('$threadId|$e'));
      if (linked || removed) out.add((legacyThreadId: threadId, cardId: cardId, state: linked ? 'linked' : 'removed', basisCardRevision: runRevision));
    }
  }
  return out;
}

/// 这条（事件, 线）上最后一次有效人工操作是明确的拒绝：delete，或 set 且显式 state='rejected'。
/// 只看直接针对这条线的人工操作：只改 is_key / kind 的不算（移出是永久的，会挡住第 6 步的 AI 挂卡）；
/// 旧的"改归到别的线"命令会对原线写一条显式拒绝，照它算。
bool _explicitlyRejected(List<Row> overrides, String eventKey, String threadId) {
  String? state;
  for (final o in overrides) {
    if (o['event_key'] != eventKey || o['thread_id'] != threadId) continue;
    if (o['operation'] == 'delete') state = 'rejected';
    if (o['operation'] == 'set') {
      if ((jsonDecode(o['value_json'] as String) as Map)['state'] case final String x) state = x;
    }
  }
  return state == 'rejected';
}

/// [cutoff]（线归档 / 卡片进回收站的时刻，取早的）之前这一轮次的最后一份解析输出；没有截止就取最后一份。按截止时刻缓存。
Future<Row?> _output(Store s, Map<int?, Row?> cache, String cardId, String runId, int? cutoff) async {
  if (cache.containsKey(cutoff)) return cache[cutoff];
  return cache[cutoff] = (await s.q('SELECT payload_json FROM thread_resolution_outputs WHERE card_id=? AND source_run_id=?'
          "${cutoff == null ? '' : ' AND created_utc_ms <= ?'} ORDER BY created_utc_ms DESC, rowid DESC LIMIT 1", [cardId, runId, ?cutoff]))
      .firstOrNull;
}

/// 冻结重算这张卡对 [threadId] 是否归入（与旧投影同一规则，但不排除归档目标）：
/// 解析输出 [output] → 去掉永久拒绝、没有有效人工依据的 manual → 按时间叠人工覆盖 → 去掉模型判"无关"的。
bool _foldLinked(Row? output, List<String> events, List<Row> overrides, Set<String> rules, String threadId) {
  final manualPairs = {for (final o in overrides) (o['event_key'] as String, o['thread_id'] as String)};
  final links = <(String, String), Map<String, Object?>>{};
  if (output != null) {
    for (final a in ((jsonDecode(output['payload_json'] as String) as Map)['links'] as List? ?? const []).cast<Map>()) {
      final key = (a['event_key'] as String, a['thread_id'] as String);
      if (!events.contains(key.$1) || rules.contains('${key.$2}|${key.$1}') || (a['via'] == 'manual' && !manualPairs.contains(key))) continue;
      links[key] = {...a.cast<String, Object?>()};
    }
  }
  for (final o in overrides) {
    final key = (o['event_key'] as String, o['thread_id'] as String);
    if (!events.contains(key.$1)) continue;
    final f = links.putIfAbsent(key, () => {'state': 'rejected', 'via': 'manual'});
    if (o['operation'] == 'delete') {
      f['state'] = 'rejected';
    } else if (o['operation'] == 'set') {
      final value = (jsonDecode(o['value_json'] as String) as Map).cast<String, Object?>();
      f.addAll(value);
      if (value.containsKey('state')) f['via'] = 'manual';
      if (f['state'] == 'linked') {
        for (final previous in links.entries) {
          if (previous.key.$1 == key.$1 && previous.key != key) previous.value['state'] = 'rejected';
        }
      }
    }
  }
  for (final MapEntry(key: key, value: f) in links.entries) {
    if (key.$2 != threadId) continue;
    final raw = f['kind_raw'] ?? f['kind'] ?? 'mention', confidence = (f['kind_confidence'] as num?)?.toDouble() ?? (f['kind'] != null ? 1.0 : 0.0);
    if (f['kind'] == null && raw == 'unrelated' && confidence >= .5 && f['via'] != 'manual') continue;
    if (f['state'] == 'linked') return true;
  }
  return false;
}
