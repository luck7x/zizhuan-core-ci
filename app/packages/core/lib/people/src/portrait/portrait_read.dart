// AI 人物画像的读取与"不对"（2026-12-14）：画像页要的内容（画像、划掉的、任务状态）、依据卡片；
// 用户点"不对"：画像里的一句记进 portrait_revocations（下次分析告诉模型、不再显示）；关系网里核对后的一对人的关系：这对人的全部证据
// 记 revoked_utc_ms（重抽也不写回），结论删掉（docs/person-knowledge-plan.md §4）。
// 都可以马上撤回（撤销条）。这些都是 AI 的东西，不进命令日志，也不碰用户自己的标签、分组、关系。
import 'dart:convert';

import '../../../infra/src/db/store.dart';
import '../knowledge/archive.dart' show pairKeyOf;
import '../network/person_network.dart' show canonicalPeople;
import 'portrait_check.dart' show withoutCodes;
import 'portrait_jobs.dart';

class PortraitView {
  const PortraitView({required this.portrait, required this.generatedUtcMs, required this.model, required this.revoked, required this.job});
  final Map<String, Object?>? portrait; // 校验过的画像（卡片已是 id）；还没分析过为 null
  final int? generatedUtcMs;
  final String? model;
  final Map<String, String> revoked; // 划掉的原话 → 记录 id
  final ({String state, String? error, int? nextUtcMs})? job; // 正在排队 / 分析 / 等待；最近一次失败（dead）也给出
  bool get working => job != null && const {'queued', 'running', 'retry_wait', 'waiting_dependency'}.contains(job!.state);
}

/// 0.7 之前存下的画像，正文里可能还夹着依据编号：给人看的字段去掉。
Object? _clean(Object? v, [String key = '']) => switch (v) {
      final Map m => {for (final e in m.entries) e.key as String: _clean(e.value, e.key as String)},
      final List l => [for (final x in l) _clean(x, key)],
      final String t when const {'summary', 'network', 'statement', 'gaps', 'questions'}.contains(key) => withoutCodes(t),
      _ => v,
    };

Future<PortraitView> readPortraitView(Store s, String personId) async {
  final row = (await s.q('SELECT portrait_json, generated_utc_ms, model FROM person_portraits WHERE person_id=?', [personId])).firstOrNull;
  final revoked = {
    for (final r in await s.q('SELECT id, text FROM portrait_revocations WHERE person_id=? ORDER BY created_utc_ms', [personId])) withoutCodes(r['text'] as String): r['id'] as String,
  };
  final last = (await personPortraitQueue(s).jobsFor(personId)).lastOrNull;
  final job = last == null || const {'done', 'cancelled'}.contains(last['state'])
      ? null
      : (state: last['state'] as String, error: last['last_error_class'] as String?, nextUtcMs: last['next_attempt_utc_ms'] as int?);
  return PortraitView(
    portrait: row == null ? null : (_clean(jsonDecode(row['portrait_json'] as String)) as Map).cast<String, Object?>(),
    generatedUtcMs: row?['generated_utc_ms'] as int?,
    model: row?['model'] as String?,
    revoked: revoked,
    job: job,
  );
}

/// 依据卡片（按时间；删掉的不列）。
Future<List<({String id, String date, String text})>> portraitCards(Store s, List<String> ids) async => ids.isEmpty
    ? const []
    : [
        for (final r in await s.q('SELECT id, record_date, content FROM cards WHERE deleted_utc_ms IS NULL AND id IN (${List.filled(ids.length, '?').join(',')}) '
            'ORDER BY record_date, input_utc_ms', ids))
          (id: r['id'] as String, date: r['record_date'] as String, text: r['content'] as String),
      ];

/// 画像里的一句"不对"。返回记录 id（撤回用）。
Future<String> revokePortraitItem(Store s, String personId, String text) => s.tx(() async {
      final id = s.newId();
      await s.x('INSERT INTO portrait_revocations (id, person_id, text, created_utc_ms) VALUES (?, ?, ?, ?)', [id, personId, text.trim(), s.now]);
      return id;
    });

Future<void> undoPortraitRevocation(Store s, String id) => s.x('DELETE FROM portrait_revocations WHERE id=?', [id]);

/// 撤销"不对"用的快照：划掉的证据、删掉的结论。
typedef BeliefRevocation = ({List<String> evidence, List<Row> beliefs});

/// 两个人（合并后的 id，一端可以是"我"）之间的关系"不对"：两人之间没被划掉的证据全部划掉，结论删掉。
Future<BeliefRevocation> revokeBelief(Store s, String a, String b) => s.tx(() async {
      final canon = await canonicalPeople(s), pair = pairKeyOf(a, b);
      String of(Row r) => pairKeyOf(canon[r['a_person_id']] ?? r['a_person_id'] as String, canon[r['b_person_id']] ?? r['b_person_id'] as String);
      final evidence = [for (final r in await s.q('SELECT id, a_person_id, b_person_id FROM ai_relations WHERE revoked_utc_ms IS NULL')) if (of(r) == pair) r['id'] as String];
      for (final id in evidence) {
        await s.x('UPDATE ai_relations SET revoked_utc_ms=? WHERE id=?', [s.now, id]);
      }
      final beliefs = [for (final r in await s.q('SELECT * FROM relation_beliefs')) if (of(r) == pair) r];
      for (final r in beliefs) {
        await s.x('DELETE FROM relation_beliefs WHERE pair_key=?', [r['pair_key']]);
      }
      return (evidence: evidence, beliefs: beliefs);
    });

Future<void> undoBeliefRevocation(Store s, BeliefRevocation r) => s.tx(() async {
      for (final id in r.evidence) {
        await s.x('UPDATE ai_relations SET revoked_utc_ms=NULL WHERE id=?', [id]);
      }
      for (final row in r.beliefs) {
        await s.x('INSERT OR REPLACE INTO relation_beliefs (${row.keys.join(',')}) VALUES (${List.filled(row.length, '?').join(',')})', row.values.toList());
      }
    });
