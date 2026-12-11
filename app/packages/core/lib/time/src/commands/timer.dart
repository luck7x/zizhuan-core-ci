// 计时（2026-12-10 用户定）：记录时打开"自动往后计时"，记下开始，不定结束，一直计到点"结束"，存成一个时间块（5 分钟一档）。
// 到点自动结束：每次计时有自己的"最长"（默认取分类的预设：休息 12 小时、其它 3 小时；分类面板里每个分类可改，存 settings 的
// time_category_max_min），普通分类还不跨过这一天的日界线；休息（预设 rest，或分类名带"休息""睡"）可以跨天——跨过日界线的休息，
// 时间页把新的一天从入睡那一刻算起（domain/day_window.dart 的 restShiftedWindow）。
// 计时中的状态放 settings 表（time_timer），同一时间只计一个：开始新的，先把正在计的结束。
import 'dart:convert';
import 'dart:math' as math;

import 'package:characters/characters.dart';

import '../../../base/src/logical_day.dart' show logicalDate, utcMsToWall, wallToUtcMs;
import '../../../infra/src/commands/command_log.dart';
import '../../../infra/src/db/store.dart';
import 'time_blocks.dart';

const timerSetting = 'time_timer';
const categoryMaxSetting = 'time_category_max_min'; // {分类 id: 最长分钟}
const maxMinLow = 30, maxMinHigh = 720, maxMinStep = 30; // "最长"可选半小时到 12 小时，半小时一档
const _step = 300000;

/// 分类没设过"最长"时的默认：休息 12 小时，其它 3 小时。
int defaultMaxMin(bool rest) => rest ? 720 : 180;
bool validMaxMin(int m) => m >= maxMinLow && m <= maxMinHigh && m % maxMinStep == 0;

class RunningTimer {
  const RunningTimer({required this.startUtcMs, this.title = '', this.categoryId, this.bigEventId, this.note = '', this.maxMin = 180});
  factory RunningTimer.fromJson(Map<String, Object?> j) => RunningTimer(startUtcMs: j['start'] as int, title: j['title'] as String? ?? '',
      categoryId: j['category'] as String?, bigEventId: j['event'] as String?, note: j['note'] as String? ?? '', maxMin: j['max'] as int? ?? 180);
  final int startUtcMs, maxMin; // maxMin：这次最长计多少分钟
  final String title, note;
  final String? categoryId, bigEventId;
  Map<String, Object?> toJson() => {'start': startUtcMs, 'title': title, 'category': categoryId, 'event': bigEventId, 'note': note, 'max': maxMin};
}

/// 结束计时存成的块：块 id、撤销凭据（撤销时再交给 [TimerCommands.resume] 接着计）、原来的计时、结束时刻。
typedef TimerStopped = ({String id, TimeUndo undo, RunningTimer timer, int endUtcMs});

bool isRestCategory(String? presetKey, String name) => presetKey == 'rest' || name.contains('休息') || name.contains('睡');

/// 计到哪里自动结束：开始 + 最长；不是休息的，还不过这一天的日界线。
int timerCapMs(int startUtcMs, {required int maxMin, required bool rest, required int boundaryMin, required String tz}) {
  final cap = startUtcMs + maxMin * 60000;
  if (rest) return cap;
  final d = logicalDate(utcMsToWall(tz, startUtcMs), boundaryMin);
  return math.min(cap, wallToUtcMs(tz, DateTime.utc(d.year, d.month, d.day + 1, boundaryMin ~/ 60, boundaryMin % 60)));
}

/// 结束时刻：现在按最近的 5 分钟取整，不超过 [cap]，至少 5 分钟。
int timerEndMs(int startUtcMs, int nowUtcMs, int cap) => math.max(startUtcMs + _step, math.min(cap, (nowUtcMs + _step ~/ 2) ~/ _step * _step));

class TimerCommands {
  TimerCommands(this.s, this.blocks, {required this.boundaryMin, required this.tz});
  final Store s;
  final TimeCommands blocks;
  final int boundaryMin;
  final String tz;

  Future<RunningTimer?> running() async {
    final r = await s.q('SELECT value_json FROM settings WHERE name=?', [timerSetting]);
    return r.isEmpty ? null : RunningTimer.fromJson(jsonDecode(r.single['value_json'] as String) as Map<String, Object?>);
  }

  Future<Map<String, Object?>?> _category(String? id) async =>
      id == null ? null : (await s.q('SELECT name, preset_key FROM time_categories WHERE id=? AND deleted_utc_ms IS NULL', [id])).firstOrNull;

  Future<bool> _rest(String? categoryId) async {
    final c = await _category(categoryId);
    return c != null && isRestCategory(c['preset_key'] as String?, c['name'] as String);
  }

  Future<int> capOf(RunningTimer t) async => timerCapMs(t.startUtcMs, maxMin: t.maxMin, rest: await _rest(t.categoryId), boundaryMin: boundaryMin, tz: tz);

  /// 各分类设过的"最长"（分钟）。
  Future<Map<String, int>> categoryMaxes() async {
    final r = await s.q('SELECT value_json FROM settings WHERE name=?', [categoryMaxSetting]);
    return r.isEmpty ? {} : (jsonDecode(r.single['value_json'] as String) as Map<String, Object?>).cast<String, int>();
  }

  /// 这个分类计时默认最长多少分钟。
  Future<int> maxFor(String? categoryId) async =>
      (categoryId == null ? null : (await categoryMaxes())[categoryId]) ?? defaultMaxMin(await _rest(categoryId));

  /// 分类面板里设"最长"。
  Future<void> setCategoryMax(String categoryId, int minutes) => s.tx(() async {
        if (!validMaxMin(minutes)) throw CommandRejected('max_invalid');
        await s.x('INSERT INTO settings (name, value_json) VALUES (?, ?) ON CONFLICT(name) DO UPDATE SET value_json = excluded.value_json',
            [categoryMaxSetting, jsonEncode({...await categoryMaxes(), categoryId: minutes})]);
      });

  Future<void> _put(RunningTimer t) => s.x('INSERT INTO settings (name, value_json) VALUES (?, ?) ON CONFLICT(name) DO UPDATE SET value_json = excluded.value_json',
      [timerSetting, jsonEncode(t.toJson())]);

  /// 开始时刻按 5 分钟向下取整；晚于现在（timer_future）、到现在已过了上限（timer_too_late：该直接填结束时间）都不收。
  Future<RunningTimer> _checked(RunningTimer t) async {
    final r = RunningTimer(startUtcMs: t.startUtcMs ~/ _step * _step, title: t.title.trim(), categoryId: t.categoryId, bigEventId: t.bigEventId,
        note: t.note.trim(), maxMin: t.maxMin);
    if (r.startUtcMs > s.now) throw CommandRejected('timer_future');
    if (!validMaxMin(r.maxMin)) throw CommandRejected('max_invalid');
    if (r.title.characters.length > 40) throw CommandRejected('title_too_long');
    if (r.note.characters.length > 500) throw CommandRejected('note_too_long');
    if (r.categoryId != null && await _category(r.categoryId) == null) throw CommandRejected('category_missing');
    if (await capOf(r) <= s.now) throw CommandRejected('timer_too_late');
    return r;
  }

  /// 开始计时；正在计的先结束，返回它存成的块（没有则 null）。
  Future<TimerStopped?> start(RunningTimer t) => s.tx(() async {
        final r = await _checked(t), prev = await stop();
        await _put(r);
        return prev;
      });

  /// 计时中改标题、分类、开始等；已经不在计时（到点自动结束了）则 timer_gone。
  Future<void> edit(RunningTimer t) => s.tx(() async {
        if (await running() == null) throw CommandRejected('timer_gone');
        await _put(await _checked(t));
      });

  /// 结束计时，存成一个块；没在计时返回 null。分类删了记成未分类，大事不再进行中就不挂。
  Future<TimerStopped?> stop() => s.tx(() async {
        final t = await running();
        if (t == null) return null;
        final end = timerEndMs(t.startUtcMs, s.now, await capOf(t));
        await s.x('DELETE FROM settings WHERE name=?', [timerSetting]);
        final cat = await _category(t.categoryId) == null ? null : t.categoryId;
        final event = t.bigEventId != null &&
                (await s.q("SELECT 1 FROM big_events WHERE id=? AND deleted_utc_ms IS NULL AND status='active'", [t.bigEventId])).isNotEmpty
            ? t.bigEventId
            : null;
        final (id, undo) = await blocks.createBlock(title: t.title, categoryId: cat, startUtcMs: t.startUtcMs, endUtcMs: end, note: t.note, tz: tz, bigEventId: event);
        return (id: id, undo: undo, timer: t, endUtcMs: end);
      });

  /// 到点了就自动结束（开库时、时间页每分钟）；返回存成的块 id，没到点或没在计时返回 null。
  Future<String?> settle() => s.tx(() async {
        final t = await running();
        if (t == null || s.now < await capOf(t)) return null;
        return (await stop())?.id;
      });

  /// 放弃这次计时（不存块）；返回原来的状态，撤销时交给 [resume]。
  Future<RunningTimer?> discard() => s.tx(() async {
        final t = await running();
        await s.x('DELETE FROM settings WHERE name=?', [timerSetting]);
        return t;
      });

  /// 撤销"结束"或"放弃"：接着计（已经在计别的就不动，返回 false）。
  Future<bool> resume(RunningTimer t) => s.tx(() async {
        if (await running() != null) return false;
        await _put(t);
        return true;
      });
}
