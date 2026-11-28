import '../ai/thread_decider.dart';
import '../../../../search/src/search.dart';
import '../../../../infra/src/db/store.dart';
import 'thread_context.dart';

/// 无需其它模型依赖。拒绝过滤先于 top-10 / 最近5条截取，避免被排除项挤占召回。
Future<Map<String, List<ThreadCandidate>>> recallThreadCandidates(
  Store s,
  ThreadContext context,
  Map<(String, String), Map<String, Object?>> manual,
  Set<String> rejected,
) async {
  final recent = await s.q(
    "SELECT t.id,MAX(CASE WHEN c.id IS NOT NULL THEN COALESCE(e.sort_utc_ms,c.input_utc_ms) ELSE t.created_utc_ms END) AS last_at,t.created_utc_ms "
    "FROM threads t LEFT JOIN thread_event_links l ON l.thread_id=t.id AND l.state='linked' "
    'LEFT JOIN events e ON e.event_key=l.event_key LEFT JOIN cards c ON c.id=e.card_id '
    'AND c.deleted_utc_ms IS NULL AND e.source_revision=c.revision AND e.source_run_id=c.current_run_id '
    'WHERE t.archived_utc_ms IS NULL GROUP BY t.id ORDER BY last_at DESC,t.created_utc_ms DESC,t.rowid DESC,t.id',
  );
  final byId = {for (final t in context.candidates) t.id: t};
  final result = <String, List<ThreadCandidate>>{};
  for (final event in context.events) {
    final key = event['event_key'] as String;
    bool allowed(String id) =>
        byId.containsKey(id) &&
        !rejected.contains('$id|$key') &&
        manual[(key, id)]?['state'] != 'rejected';
    final hits = await searchIndex(
      s,
      '${event['summary'] ?? ''} ${event['text']}',
      kinds: {'thread'},
      limit: context.candidates.length,
    );
    final ids = <String>{
      ...hits.where((h) => allowed(h.id)).take(10).map((h) => h.id),
      ...recent.map((r) => r['id'] as String).where(allowed).take(5),
    };
    result[key] = [for (final id in ids) byId[id]!];
  }
  return result;
}
