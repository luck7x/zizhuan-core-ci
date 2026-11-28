import 'dart:async';
import 'dart:convert';

import '../../../../infra/src/ai/envelope.dart';
import '../ai/suggestion_decider.dart';
import '../domain/progress.dart' show effectiveProgressTime;
import '../domain/suggestions.dart';
import '../domain/keywords.dart';
import '../../../../base/src/content_hash.dart';
import '../../../../base/src/logical_day.dart';

import '../../../../infra/src/db/store.dart';
import 'thread_hint_cooldown.dart';
import '../../../../infra/src/jobs/job_queue.dart';
import '../../../../infra/src/jobs/request_quota.dart';
import '../../../../infra/src/ai/decision.dart';

Future<String?> enqueueDailySuggestion(
  Store s, {
  String tzName = 'Asia/Shanghai',
  int? dayBoundaryMin,
}) => s.tx(() async {
  final setting = await s.q(
    "SELECT value_json FROM settings WHERE name='day_boundary_min'",
  );
  final boundary =
      dayBoundaryMin ??
      (setting.isEmpty
          ? 240
          : jsonDecode(setting.single['value_json'] as String) as int);
  final day = logicalDate(
        utcMsToWall(tzName, s.now),
        boundary,
      ).toIso8601String().substring(0, 10),
      key = 'suggest:$day';
  final existing = await s.q(
    "SELECT id FROM processing_jobs WHERE kind='suggest_threads' AND idempotency_key=?",
    [key],
  );
  if (existing.isNotEmpty) return existing.first['id'] as String;
  final id = s.newId();
  await s.x(
    "INSERT INTO processing_jobs(id,kind,subject_id,idempotency_key,state,stage,created_utc_ms) VALUES (?,'suggest_threads',?,?,'queued',?,?)",
    [
      id,
      day,
      key,
      jsonEncode({'tz': tzName, 'boundary': boundary}),
      s.now,
    ],
  );
  return id;
});

Future<List<SuggestionMember>> suggestionPool(
  Store s, {
  required String day,
}) async {
  final from = plusDays(
    DateTime.parse('${day}T00:00:00Z'),
    -59,
  ).toIso8601String().substring(0, 10);
  final rows = await s.q(
    'SELECT e.*,c.content,c.record_date,c.input_utc_ms FROM events e JOIN cards c ON c.id=e.card_id '
    "WHERE c.deleted_utc_ms IS NULL AND c.record_date>=? AND c.record_date<=? AND e.source_revision=c.revision AND e.source_run_id=c.current_run_id "
    "AND e.self_project_hint='possible' AND NOT EXISTS(SELECT 1 FROM thread_event_links l WHERE l.event_key=e.event_key AND l.state IN ('linked','possible')) "
    'ORDER BY c.input_utc_ms DESC,c.id,e.ordinal,e.event_key',
    [from, day],
  );
  final pool = <SuggestionMember>[];
  for (final r in rows) {
    final at = effectiveProgressTime(
      state: 'linked',
      kind: 'progress',
      tense: r['tense'] as String,
      occursStatus: r['occurs_status'] as String,
      occursStartUtcMs: r['occurs_start_utc_ms'] as int?,
      inputUtcMs: r['input_utc_ms'] as int,
      clock: s.clock,
    );
    if (at == null) continue;
    pool.add(
      SuggestionMember(
        r['event_key'] as String,
        r['card_id'] as String,
        r['record_date'] as String,
        (r['content'] as String).substring(
          r['span_start'] as int,
          r['span_end'] as int,
        ),
        r['summary'] as String? ?? '',
      ),
    );
    if (pool.length == 200) break;
  }
  return pool;
}

Future<({String id, String title, int cards, int days, List<String> dates})?>
readOpenSuggestion(Store s) => s.tx(() async {
  final rows = await s.q(
    "SELECT * FROM thread_suggestions WHERE state='open' ORDER BY created_utc_ms,rowid LIMIT 1",
  );
  if (rows.isEmpty) return null;
  final row = rows.single,
      ids = (jsonDecode(row['member_card_ids_json'] as String) as List)
          .cast<String>()
          .toSet();
  final dates = <String>{};
  for (final id in ids) {
    final c = await s.q(
      'SELECT record_date FROM cards WHERE id=? AND deleted_utc_ms IS NULL',
      [id],
    );
    if (c.isNotEmpty) dates.add(c.single['record_date'] as String);
  }
  final sorted = dates.toList()..sort();
  return (
    id: row['id'] as String,
    title: row['title'] as String? ?? '',
    cards: ids.length,
    days: sorted.length,
    dates: sorted,
  );
});

class _SuggestionBudget implements Exception {}

class _SuggestionLost implements Exception {}

class SuggestionRunner {
  SuggestionRunner(
    this.s,
    this.decider, {
    this.renewEvery = const Duration(seconds: 20),
  }) : queue = KindJobQueue(s, kind: 'suggest_threads');
  final Store s;
  final SuggestionDecider? decider;
  final Duration renewEvery;
  final KindJobQueue queue;

  Future<JobRunResult?> runNext() async {
    final job = await queue.claim();
    if (job == null) return null;
    var lost = false, renewing = false;
    final timer = Timer.periodic(renewEvery, (_) async {
      if (lost || renewing) return;
      renewing = true;
      try {
        if (!await queue.renew(job)) lost = true;
      } catch (_) {
        lost = true;
      } finally {
        renewing = false;
      }
    });
    try {
      return await _run(job, () => lost);
    } finally {
      timer.cancel();
    }
  }

  Future<JobRunResult> _run(Row job, bool Function() lost) async {
    Future<bool> valid() async => !lost() && await queue.holds(job);
    Future<JobRunResult> finish({String? reason}) => s.tx(() async {
      if (!await valid()) return JobRunResult.lost;
      await queue.settle(job, 'done', error: reason);
      return JobRunResult.done;
    });
    if (await readOpenSuggestion(s) != null) return finish();
    final config = jsonDecode(job['stage'] as String) as Map;
    final day = logicalDate(
      utcMsToWall(config['tz'] as String, s.now),
      config['boundary'] as int,
    ).toIso8601String().substring(0, 10);
    final pool = await suggestionPool(s, day: day);
    if (pool.map((m) => m.cardId).toSet().length < 3 ||
        pool.map((m) => m.day).toSet().length < 2) {
      return finish();
    }
    final service = decider;
    if (service == null ||
        (service is ClefSuggestionDecider && !service.hasCredentials)) {
      return s.tx(() async {
        if (!await valid()) return JobRunResult.lost;
        await queue.settle(job, 'waiting_dependency', error: 'credentials');
        return JobRunResult.waiting;
      });
    }
    Future<void> before() => s.tx(() async {
      if (!await valid()) throw _SuggestionLost();
      final key = 'suggestion_calls:$day';
      final rows = await s.q('SELECT value_json FROM settings WHERE name=?', [
        key,
      ]);
      final used = rows.isEmpty
          ? 0
          : int.parse(rows.single['value_json'] as String);
      if (used >= 20 || !await reserveClefRequest(s)) throw _SuggestionBudget();
      await s.x(
        'INSERT INTO settings(name,value_json) VALUES (?,?) ON CONFLICT(name) DO UPDATE SET value_json=excluded.value_json',
        [key, '${used + 1}'],
      );
    });
    try {
      final pairs = suggestionNeighbours(pool);
      if (pairs.isEmpty) return await finish();
      final probabilities = await service.pairs([
        for (final (a, b) in pairs) (a: pool[a].text, b: pool[b].text),
      ], beforeRequest: before);
      if (probabilities.length != pairs.length ||
          probabilities.any((p) => !p.isFinite || p < 0 || p > 1)) {
        throw const DecisionError(ProviderErrorKind.badResponse);
      }
      final components = suggestionComponents(pool, [
        for (var i = 0; i < pairs.length; i++)
          if (probabilities[i] >= .8) pairs[i],
      ]).take(10).toList();
      if (components.isEmpty) return await finish();
      final coherent = await service.coherent([
        for (final c in components) c.map((m) => m.text).toList(),
      ], beforeRequest: before);
      if (coherent.length != components.length ||
          coherent.any((p) => !p.isFinite || p < 0 || p > 1)) {
        throw const DecisionError(ProviderErrorKind.badResponse);
      }
      final cooldowns = await readThreadHintCooldowns(s);
      final blocked = <int>{};
      final comparisons = <({int group, ThreadHintCooldown cooldown})>[];
      for (var i = 0; i < components.length; i++) {
        if (coherent[i] < .8) {
          blocked.add(i);
          continue;
        }
        final events = components[i].map((m) => m.eventKey).toSet();
        if (cooldowns.any((c) => c.matches(events))) {
          blocked.add(i);
          continue;
        }
        final keys = matterKeywords(
          components[i].map((m) => '${m.summary} ${m.text}').join(' '),
        );
        final ranked =
            cooldowns
                .where((c) => c.texts.any((t) => t.trim().isNotEmpty))
                .toList()
              ..sort((a, b) {
                final score = keywordSimilarity(
                  keys,
                  b.keywords,
                ).compareTo(keywordSimilarity(keys, a.keywords));
                return score != 0
                    ? score
                    : b.expiresUtcMs.compareTo(a.expiresUtcMs);
              });
        // 关键词只召回，不直接屏蔽；另取最近5项处理无词重合的同义改写。
        final recent = [...ranked]
          ..sort((a, b) => b.expiresUtcMs.compareTo(a.expiresUtcMs));
        final chosen = <String, ThreadHintCooldown>{
          for (final c
              in ranked
                  .where((c) => keywordSimilarity(keys, c.keywords) >= .10)
                  .take(5))
            c.id: c,
          for (final c in recent.take(5)) c.id: c,
        };
        for (final c in chosen.values) {
          comparisons.add((group: i, cooldown: c));
        }
      }
      final semantic = comparisons.isEmpty
          ? <double>[]
          : await service.pairs([
              for (final item in comparisons)
                (
                  a: components[item.group].map((m) => m.text).join('\n'),
                  b: item.cooldown.texts.join('\n'),
                ),
            ], beforeRequest: before);
      if (semantic.length != comparisons.length ||
          semantic.any((p) => !p.isFinite || p < 0 || p > 1)) {
        throw const DecisionError(ProviderErrorKind.badResponse);
      }
      for (var i = 0; i < semantic.length; i++) {
        if (semantic[i] >= .8) blocked.add(comparisons[i].group);
      }
      return await s.tx(() async {
        if (!await valid()) return JobRunResult.lost;
        if (await readOpenSuggestion(s) != null) return finish();
        final current = await suggestionPool(s, day: day);
        String fingerprint(List<SuggestionMember> items) => contentHash(
          jsonEncode([
            for (final m in items)
              [m.eventKey, m.cardId, m.day, m.text, m.summary],
          ]),
        );
        if (fingerprint(current) != fingerprint(pool)) {
          return finish(reason: 'context_changed');
        }
        final active = await readThreadHintCooldowns(s);
        if (jsonEncode([
              for (final c in active) [c.id, c.expiresUtcMs],
            ]) !=
            jsonEncode([
              for (final c in cooldowns) [c.id, c.expiresUtcMs],
            ])) {
          return finish(reason: 'context_changed');
        }
        for (var i = 0; i < semantic.length; i++) {
          if (semantic[i] >= .8) {
            await rememberThreadCooldownMatch(
              s,
              comparisons[i].cooldown,
              components[comparisons[i].group].map((m) => m.eventKey),
            );
          }
        }
        for (var i = 0; i < components.length; i++) {
          if (blocked.contains(i)) continue;
          final members = components[i],
              cards = members.map((m) => m.cardId).toSet(),
              id = s.newId();
          await s.x(
            "INSERT INTO thread_suggestions(id,signature,title,member_event_keys_json,member_card_ids_json,state,created_utc_ms) VALUES (?,?,?,?,?,'open',?)",
            [
              id,
              suggestionSignature(cards),
              suggestionTitle(members),
              jsonEncode(members.map((m) => m.eventKey).toList()),
              jsonEncode(cards.toList()..sort()),
              s.now,
            ],
          );
          await s.x('INSERT INTO settings(name,value_json) VALUES (?,?)', [
            'suggestion_keywords:$id',
            jsonEncode({
              'texts': members.map((m) => m.text).toList(),
              'keywords': matterKeywords(
                members.map((m) => '${m.summary} ${m.text}').join(' '),
              ).toList()..sort(),
            }),
          ]);
          break;
        }
        return finish();
      });
    } on _SuggestionBudget {
      return finish(reason: 'budget');
    } on _SuggestionLost {
      return JobRunResult.lost;
    } on DecisionError catch (e) {
      if (const {
        ProviderErrorKind.auth,
        ProviderErrorKind.paymentRequired,
        ProviderErrorKind.blockedUserAgent,
      }.contains(e.kind)) {
        return s.tx(() async {
          if (!await valid()) return JobRunResult.lost;
          await queue.settle(job, 'waiting_dependency', error: e.kind.name);
          return JobRunResult.waiting;
        });
      }
      return JobRunResult.values.byName(
        await queue.fail(
          job,
          e.kind.name,
          permanent: e.kind == ProviderErrorKind.badRequest,
        ),
      );
    } catch (_) {
      return JobRunResult.values.byName(await queue.fail(job, 'network'));
    }
  }
}
