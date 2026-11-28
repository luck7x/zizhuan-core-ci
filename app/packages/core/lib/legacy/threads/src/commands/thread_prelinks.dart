import 'dart:convert';

import '../../../../infra/src/db/store.dart';
import 'threads.dart';

const _setting = 'thread_prelinks';

Future<Map<String, Map<String, Object?>>> _read(Store s) async {
  final rows = await s.q('SELECT value_json FROM settings WHERE name=?', [_setting]);
  if (rows.isEmpty) return {};
  final map = jsonDecode(rows.single['value_json'] as String) as Map;
  return {for (final e in map.entries) e.key as String: (e.value as Map).cast<String, Object?>()};
}

Future<void> _write(Store s, Map<String, Map<String, Object?>> prelinks) => s.x(
    'INSERT INTO settings (name,value_json) VALUES (?,?) ON CONFLICT(name) DO UPDATE SET value_json=excluded.value_json',
    [_setting, jsonEncode(prelinks)]);

Future<void> putThreadPrelink(Store s, String cardId, String threadId, int revision) => s.tx(() async {
  final prelinks = await _read(s);
  prelinks[cardId] = {'threadId': threadId, 'revision': revision, 'state': 'waiting', 'createdUtcMs': s.now};
  await _write(s, prelinks);
});

Future<void> removeThreadPrelink(Store s, String cardId) => s.tx(() async {
  final prelinks = await _read(s);
  if (prelinks.remove(cardId) != null) await _write(s, prelinks);
});

Future<List<({String cardId, String threadId, String state})>> readThreadPrelinks(Store s, {String? threadId}) => s.tx(() async {
  final prelinks = await _read(s);
  return [for (final e in prelinks.entries)
    if (threadId == null || e.value['threadId'] == threadId)
      (cardId: e.key, threadId: e.value['threadId'] as String, state: e.value['state'] as String)];
});

/// 发布后或启动时调用；每条独立提交。异常只回滚当前条，保留它供下次重试。
Future<void> applyThreadPrelinks(Store s) async {
  List<String> ids;
  try { ids = await s.tx(() async => (await _read(s)).keys.toList()); } catch (_) { return; }
  for (final cardId in ids) {
    try {
      await s.tx(() async {
        final prelinks = await _read(s), prelink = prelinks[cardId];
        if (prelink == null) return;
        final cards = await s.q('SELECT * FROM cards WHERE id=?', [cardId]);
        final threadId = prelink['threadId'] as String;
        final threads = await s.q('SELECT id FROM threads WHERE id=? AND archived_utc_ms IS NULL', [threadId]);
        if (cards.isEmpty || cards.single['deleted_utc_ms'] != null || cards.single['revision'] != prelink['revision'] || threads.isEmpty) {
          prelinks.remove(cardId);
          await _write(s, prelinks);
          return;
        }
        final card = cards.single;
        final run = await s.q("SELECT id FROM analysis_runs WHERE id=? AND card_id=? AND card_revision=? AND outcome IN ('done','partial')",
            [card['current_run_id'], cardId, card['revision']]);
        if (run.isEmpty) {
          // fallback 的整卡占位事件不能代表已识别的一件事，留待下一次识别成功。
          if (prelink['state'] != 'waiting') {
            prelink['state'] = 'waiting';
            await _write(s, prelinks);
          }
          return;
        }
        final events = await s.q('SELECT event_key FROM events WHERE card_id=? AND source_revision=? AND source_run_id=? ORDER BY ordinal',
            [cardId, card['revision'], card['current_run_id']]);
        if (events.length != 1) {
          final state = events.isEmpty ? 'waiting' : 'needs_choice';
          if (prelink['state'] != state) {
            prelink['state'] = state;
            await _write(s, prelinks);
          }
          return;
        }
        final key = events.single['event_key'] as String;
        final current = await s.q("SELECT thread_id,via FROM thread_event_links WHERE event_key=? AND state='linked'", [key]);
        final elsewhere = current.isNotEmpty && current.single['thread_id'] != threadId;
        if (!elsewhere || current.single['via'] != 'manual') {
          await ThreadCommands(s).linkThread(key, threadId,
              fromThreadId: elsewhere ? current.single['thread_id'] as String : null,
              expectedRevision: card['revision'] as int, expectedRunId: card['current_run_id'] as String);
        }
        // 重读再删，避免人工归属内部未来增加 prelink 写入时覆盖其它条目。
        await removeThreadPrelink(s, cardId);
      });
    } catch (_) {
      // 链接、命令日志和 settings 同事务回滚；已发布的分析轮次不受影响。
    }
  }
}
