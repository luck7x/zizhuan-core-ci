import 'dart:convert';

import 'package:crypto/crypto.dart';

import '../ai/thread_decider.dart';
import '../../../../people/src/domain/identity.dart';
import '../../../../infra/src/db/store.dart';
import '../../../../search/src/search_index_store.dart' show refreshSearchIndex;

const threadResolutionVersion = 'clef-threads-3-bm25';

class ThreadContext {
  ThreadContext(this.card, this.events, this.candidates, this.hash);
  final Row card;
  final List<Row> events;
  final List<ThreadCandidate> candidates;
  final String hash;
  String get cardId => card['id'] as String;
  String get runId => card['current_run_id'] as String;
}

Future<ThreadContext?> readThreadContext(Store s, String cardId) async {
  final cards = await s.q(
    'SELECT c.* FROM cards c JOIN analysis_runs r ON r.id=c.current_run_id '
    'WHERE c.id=? AND c.deleted_utc_ms IS NULL AND r.card_revision=c.revision',
    [cardId],
  );
  if (cards.isEmpty) return null;
  final card = cards.single;
  final events = [
    for (final e in await s.q(
      'SELECT event_key, ordinal, span_start, span_end, summary, tense, occurs_status, occurs_start_utc_ms FROM events '
      'WHERE card_id=? AND source_revision=? AND source_run_id=? ORDER BY ordinal',
      [cardId, card['revision'], card['current_run_id']],
    ))
      {...e},
  ];
  for (final event in events) {
    event['text'] = (card['content'] as String).substring(
      event['span_start'] as int,
      event['span_end'] as int,
    );
  }
  final candidates = <ThreadCandidate>[];
  for (final t in await s.q(
    'SELECT id, title FROM threads WHERE archived_utc_ms IS NULL ORDER BY id',
  )) {
    final aliases = (await s.q(
      'SELECT alias_norm FROM thread_aliases WHERE thread_id=? ORDER BY alias_norm,id',
      [t['id']],
    )).map((a) => a['alias_norm'] as String).toSet().toList();
    candidates.add((
      id: t['id'] as String,
      title: t['title'] as String,
      aliases: aliases,
    ));
  }
  // 拒绝会改变该事件实际可选的候选集合；撤销后回到原上下文，可直接复用原来的不可变观察。
  final rejected = await rejectedThreadLinks(s),
      hand = foldManualThreadLinks(await readManualThreadLinks(s, cardId));
  final exclusions = [
    for (final e in events)
      for (final t in candidates)
        if (rejected.contains('${t.id}|${e['event_key']}') ||
            hand[(e['event_key'], t.id)]?['state'] == 'rejected')
          '${t.id}|${e['event_key']}',
  ]..sort();
  if (candidates.length > 15) await s.tx(() => refreshSearchIndex(s.db));
  final retrieval = candidates.length <= 15
      ? <Row>[]
      : await s.q(
          "SELECT owner_id,title_raw,body_raw FROM search_index WHERE kind='thread' ORDER BY owner_id",
        );
  final activity = candidates.length <= 15
      ? <Row>[]
      : await s.q(
          "SELECT t.id,t.created_utc_ms,MAX(CASE WHEN c.id IS NOT NULL THEN COALESCE(e.sort_utc_ms,c.input_utc_ms) ELSE t.created_utc_ms END) AS last_at FROM threads t LEFT JOIN thread_event_links l ON l.thread_id=t.id AND l.state='linked' LEFT JOIN events e ON e.event_key=l.event_key LEFT JOIN cards c ON c.id=e.card_id AND c.deleted_utc_ms IS NULL AND e.source_revision=c.revision AND e.source_run_id=c.current_run_id WHERE t.archived_utc_ms IS NULL GROUP BY t.id ORDER BY t.id",
        );
  final hash = sha256
      .convert(
        utf8.encode(
          jsonEncode([
            threadResolutionVersion,
            card['current_run_id'],
            card['revision'],
            card['input_utc_ms'],
            events,
            retrieval,
            activity,
            [
              for (final t in candidates) [t.id, t.title, t.aliases],
            ],
            exclusions,
          ]),
        ),
      )
      .toString();
  return ThreadContext(card, events, candidates, hash);
}

/// 人工层独立求值；worker 选候选、投影叠加都读同一份内容。
Future<List<Row>> readManualThreadLinks(Store s, String cardId) async => s.q(
  "SELECT o.* FROM user_overrides o JOIN threads t ON t.id=o.thread_id "
  "WHERE o.card_id=? AND o.target_kind='thread_link' AND o.revoked_utc_ms IS NULL AND o.remap_state IN ('ok','remapped') "
  'AND t.archived_utc_ms IS NULL ORDER BY o.created_utc_ms,o.id',
  [cardId],
);

Map<(String, String), Map<String, Object?>> foldManualThreadLinks(
  List<Row> overrides,
) {
  final result = <(String, String), Map<String, Object?>>{};
  for (final o in overrides) {
    final key = (o['event_key'] as String, o['thread_id'] as String);
    final value = result.putIfAbsent(key, () => {});
    if (o['operation'] == 'delete') value['state'] = 'rejected';
    if (o['operation'] == 'set') {
      value.addAll(
        (jsonDecode(o['value_json'] as String) as Map).cast<String, Object?>(),
      );
      if (value['state'] == 'linked') {
        for (final previous in result.entries) {
          if (previous.key.$1 == key.$1 && previous.key != key) {
            previous.value['state'] = 'rejected';
          }
        }
      }
    }
  }
  return result;
}

Future<Set<String>> rejectedThreadLinks(Store s) async => {
  for (final r in await s.q(
    "SELECT rule_key FROM rejection_rules WHERE kind='thread_link' AND revoked_utc_ms IS NULL",
  ))
    r['rule_key'] as String,
};

List<Row> deterministicThreadLinks(
  ThreadContext context,
  Map<(String, String), Map<String, Object?>> manual,
  Set<String> rejected,
) {
  final links = <Row>[];
  for (final e in context.events) {
    final key = e['event_key'] as String;
    final hand = manual.entries
        .where((m) => m.key.$1 == key && m.value['state'] == 'linked')
        .firstOrNull;
    if (hand != null) {
      links.add({
        'event_key': key,
        'thread_id': hand.key.$2,
        'state': 'linked',
        'via': 'manual',
      });
      continue;
    }
    final text = normalizePersonText(e['text'] as String);
    final matches = context.candidates
        .where(
          (t) =>
              !rejected.contains('${t.id}|$key') &&
              manual[(key, t.id)]?['state'] != 'rejected' &&
              [
                normalizePersonText(t.title),
                ...t.aliases,
              ].any((alias) => alias.isNotEmpty && text.contains(alias)),
        )
        .toList();
    for (final t in matches) {
      links.add({
        'event_key': key,
        'thread_id': t.id,
        'state': matches.length == 1 ? 'linked' : 'possible',
        'via': 'alias',
      });
    }
  }
  return links;
}
