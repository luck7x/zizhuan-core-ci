import 'dart:convert';

import 'package:characters/characters.dart';

import '../../../../base/src/logical_day.dart';
import '../../../../infra/src/db/store.dart';
import 'thread_hint_cooldown.dart';

String instantThreadTitle(String summary) {
  String trimPunctuation(String text) => text.replaceAll(
    RegExp(r'^[\s\p{P}\p{S}]+|[\s\p{P}\p{S}]+$', unicode: true),
    '',
  );
  final first = trimPunctuation(summary.split(RegExp(r'[，,、；;：:]')).first);
  final title = first.characters.length >= 2 ? first : trimPunctuation(summary);
  return title.characters.take(12).join();
}

Future<
  List<
    ({
      String eventKey,
      String cardId,
      String title,
      int revision,
      String? runId,
    })
  >
>
readInstantThreadHints(Store s, {String? cardId}) => s.tx(() async {
  final settings = await s.q(
    "SELECT value_json FROM settings WHERE name='day_boundary_min'",
  );
  final boundary = settings.isEmpty
      ? 240
      : jsonDecode(settings.single['value_json'] as String) as int;
  final today = logicalDate(utcMsToWall('Asia/Shanghai', s.now), boundary);
  final from = plusDays(today, -6).toIso8601String().substring(0, 10),
      day = today.toIso8601String().substring(0, 10);
  final rows = await s.q(
    'SELECT e.*,c.content,c.revision,c.current_run_id FROM events e JOIN cards c ON c.id=e.card_id '
    "WHERE c.deleted_utc_ms IS NULL AND e.source_revision=c.revision AND e.source_run_id=c.current_run_id AND e.self_project_hint='possible' "
    "AND e.tense IN ('past','ongoing','planned') AND NOT EXISTS(SELECT 1 FROM thread_event_links l WHERE l.event_key=e.event_key AND l.state IN ('linked','possible')) "
    '${cardId == null ? 'AND c.record_date>=? AND c.record_date<=?' : 'AND c.id=?'} ORDER BY c.input_utc_ms DESC,c.id,e.ordinal,e.event_key',
    cardId == null ? [from, day] : [cardId],
  );
  final cooldowns = await readThreadHintCooldowns(s);
  final hints =
      <
        ({
          String eventKey,
          String cardId,
          String title,
          int revision,
          String? runId,
        })
      >[];
  for (final event in rows) {
    final key = event['event_key'] as String, card = event['card_id'] as String;
    if (cooldowns.any((c) => c.matches({key}))) continue;
    hints.add((
      eventKey: key,
      cardId: card,
      title: instantThreadTitle(event['summary'] as String? ?? ''),
      revision: event['revision'] as int,
      runId: event['current_run_id'] as String?,
    ));
  }
  return hints;
});
