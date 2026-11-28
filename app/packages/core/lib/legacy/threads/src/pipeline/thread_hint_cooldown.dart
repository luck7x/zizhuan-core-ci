import 'dart:convert';

import '../../../../infra/src/commands/command_log.dart';
import '../domain/suggestions.dart';
import '../domain/keywords.dart';
import '../../../../infra/src/db/store.dart';

const _cooldownDuration = Duration(days: 30);

class ThreadHintCooldown {
  ThreadHintCooldown(
    this.id,
    this.eventKeys,
    this.cardIds,
    this.texts,
    this.keywords,
    this.expiresUtcMs,
    this.matchedEvents,
  );
  final String id;
  final Set<String> eventKeys, cardIds, keywords, matchedEvents;
  final List<String> texts;
  final int expiresUtcMs;
  bool matches(Set<String> events) =>
      events.intersection(matchedEvents).isNotEmpty ||
      sameSuggestion(events, eventKeys);
}

Future<List<String>> threadHintTexts(Store s, List<String> events) async {
  final result = <String>[];
  for (final key in events) {
    final rows = await s.q(
      'SELECT e.summary,c.content,e.span_start,e.span_end FROM events e JOIN cards c ON c.id=e.card_id WHERE e.event_key=?',
      [key],
    );
    if (rows.isEmpty) continue;
    final row = rows.single;
    result.add(
      '${row['summary'] ?? ''} ${(row['content'] as String).substring(row['span_start'] as int, row['span_end'] as int)}',
    );
  }
  return result;
}

Future<void> writeThreadHintCooldown(
  Store s,
  String command,
  List<String> events,
  List<String> cards,
) async {
  final journal = CommandJournal(s), texts = await threadHintTexts(s, events);
  final args = (jsonDecode(
    (await s.q('SELECT args_json FROM command_log WHERE id=?', [
          command,
        ])).single['args_json']
        as String,
  ) as Map).cast<String, Object?>();
  await journal.updateArgs(command, {
    ...args,
    'newThreadCooldown': {
      'events': events,
      'cards': cards,
      'texts': texts,
      'keywords': matterKeywords(texts.join('\n')).toList()..sort(),
      'expiresUtcMs': s.now + _cooldownDuration.inMilliseconds,
    },
  });
  for (final event in events.toSet()) {
    final key = suggestionSignature([event]);
    for (final old in await s.q(
      "SELECT id FROM rejection_rules WHERE kind='new_thread' AND rule_key=? AND revoked_utc_ms IS NULL",
      [key],
    )) {
      await journal.revoke('rejection_rules', old['id'] as String, command);
    }
    await journal.insertOwned('rejection_rules', command, {
      'id': s.newId(),
      'kind': 'new_thread',
      'rule_key': key,
      'rejected_utc_ms': s.now,
      'expires_utc_ms': s.now + _cooldownDuration.inMilliseconds,
    });
  }
}

Future<List<ThreadHintCooldown>> readThreadHintCooldowns(Store s) async {
  final result = <ThreadHintCooldown>[], covered = <String>{};
  Future<void> add(
    String id,
    Set<String> events,
    Set<String> cards,
    List<String> texts,
    Set<String> keywords,
    int expires,
  ) async {
    final cache = await s.q('SELECT value_json FROM settings WHERE name=?', [
      'thread_cooldown_matches:$id',
    ]);
    final matched = cache.isEmpty
        ? <String>{}
        : (jsonDecode(cache.single['value_json'] as String) as List)
              .cast<String>()
              .toSet();
    result.add(
      ThreadHintCooldown(id, events, cards, texts, keywords, expires, matched),
    );
  }

  final rows = await s.q(
    "SELECT c.id,c.args_json,MAX(r.expires_utc_ms) AS expires FROM rejection_rules r JOIN command_log c ON c.id=r.origin_command_id "
    "WHERE r.kind='new_thread' AND r.revoked_utc_ms IS NULL AND r.expires_utc_ms>=? AND c.undone_utc_ms IS NULL GROUP BY c.id",
    [s.now],
  );
  for (final row in rows) {
    final args = jsonDecode(row['args_json'] as String) as Map,
        data = args['newThreadCooldown'] as Map?;
    if (data == null) continue;
    if (args['suggestionId'] is String) {
      covered.add(args['suggestionId'] as String);
    }
    final events = (data['events'] as List).cast<String>().toSet(),
        cards = (data['cards'] as List).cast<String>().toSet();
    final texts = (data['texts'] as List? ?? []).cast<String>();
    await add(
      row['id'] as String,
      events,
      cards,
      texts,
      (data['keywords'] as List? ?? []).cast<String>().toSet(),
      row['expires'] as int,
    );
  }
  // 兼容更早的拒绝建议：保留成员与到期时间；迁移尽力回填文字快照。
  for (final old in await s.q(
    "SELECT * FROM thread_suggestions WHERE state='rejected'",
  )) {
    if (covered.contains(old['id'])) continue;
    final command = await s.q(
      "SELECT created_utc_ms FROM command_log WHERE kind='rejectSuggestion' AND undone_utc_ms IS NULL "
      "AND json_valid(args_json) AND json_extract(args_json,'\$.suggestionId')=? ORDER BY rowid DESC LIMIT 1",
      [old['id']],
    );
    final expires =
        (command.isEmpty
                ? old['created_utc_ms']
                : command.single['created_utc_ms'])
            as int;
    final until = expires + _cooldownDuration.inMilliseconds;
    if (until < s.now) continue;
    final snapshot = await s.q('SELECT value_json FROM settings WHERE name=?', [
      'suggestion_keywords:${old['id']}',
    ]);
    final data = snapshot.isEmpty
        ? <String, Object?>{}
        : jsonDecode(snapshot.single['value_json'] as String) as Map;
    await add(
      'suggestion:${old['id']}',
      (jsonDecode(old['member_event_keys_json'] as String) as List)
          .cast<String>()
          .toSet(),
      (jsonDecode(old['member_card_ids_json'] as String) as List)
          .cast<String>()
          .toSet(),
      (data['texts'] as List? ?? [old['title'] ?? '']).cast<String>(),
      (data['keywords'] as List? ?? []).cast<String>().toSet(),
      until,
    );
  }
  return result;
}

/// 只由后台 clef 已确认的同事项写入；界面仅消费缓存，不发模型请求。
Future<void> rememberThreadCooldownMatch(
  Store s,
  ThreadHintCooldown cooldown,
  Iterable<String> events,
) async {
  final current = (await readThreadHintCooldowns(s))
      .where((c) => c.id == cooldown.id)
      .firstOrNull;
  if (current == null) return; // 网络在途期间撤销 / 到期，不能迟到恢复冷却。
  final keys = {...current.matchedEvents, ...events}.toList()..sort();
  await s.x(
    'INSERT INTO settings(name,value_json) VALUES (?,?) ON CONFLICT(name) DO UPDATE SET value_json=excluded.value_json',
    ['thread_cooldown_matches:${cooldown.id}', jsonEncode(keys)],
  );
}
