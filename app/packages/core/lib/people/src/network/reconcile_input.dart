// 按对核对（docs/person-knowledge-plan.md §4）的输入与输出校验。一对人 = 合并后的两个人（一端可以是"我"，两端都还在、没归档）；
// 证据 = 这对人没被划掉、卡片还在的全部 ai_relations。输入：两人的档案（不带编号）、用户标的关系（和"我"的一对用"和你"）、全部证据。
// 指纹 = 提示词版本 + 投票次数 + 整段输入 + 证据 id：证据或双方用户资料变了就重新核对。
// 每对独立核对 [reconcileVotes] 次（自一致性，docs/person-knowledge-plan.md §4.1）：全部一致才进图谱，不一致的交给用户确认。
import 'dart:convert';

import '../../../base/src/content_hash.dart';
import '../../../infra/src/db/store.dart';
import '../ai/person_network_assets.dart';
import '../domain/model_refs.dart';
import '../knowledge/archive.dart';
import 'person_network.dart' show canonicalPeople;
import 'relations_check.dart' show relationCategories;

const reconcileVotes = 3;

class ReconcileInput {
  ReconcileInput(this.pairKey, this.message, this.evidence)
      : hash = contentHash(jsonEncode([relationReconcilePromptVersion, reconcileVotes, message, ...evidence.values]));
  final String pairKey, message, hash;
  final Map<String, String> evidence; // 编号 e1、e2…… → ai_relations.id
  String get a => pairKey.split('|').first;
  String get b => pairKey.split('|').last;
}

/// 现在所有有证据的一对人的核对输入（[only]：只要这一对）。
Future<Map<String, ReconcileInput>> readReconcileInputs(Store s, {String? only}) async {
  final canon = await canonicalPeople(s);
  final selfId = (await s.q('SELECT id FROM people WHERE is_self = 1')).firstOrNull?['id'] as String?;
  final live = {
    ?selfId,
    for (final r in await s.q('SELECT id FROM people WHERE merged_into IS NULL AND is_self = 0 AND archived_utc_ms IS NULL')) r['id'] as String,
  };
  final pairs = <String, List<Row>>{};
  for (final r in await s.q('SELECT r.*, c.record_date FROM ai_relations r JOIN cards c ON c.id = r.card_id AND c.deleted_utc_ms IS NULL '
      'WHERE r.revoked_utc_ms IS NULL ORDER BY c.record_date, c.input_utc_ms, r.rowid')) {
    final a = canon[r['a_person_id']] ?? r['a_person_id'] as String, b = canon[r['b_person_id']] ?? r['b_person_id'] as String;
    if (a == b || !live.contains(a) || !live.contains(b)) continue;
    final key = pairKeyOf(a, b);
    if (only == null || key == only) pairs.putIfAbsent(key, () => []).add({...r, 'a': a, 'b': b});
  }
  if (pairs.isEmpty) return const {};
  final archive = await readArchive(s, include: {for (final k in pairs.keys) ...k.split('|')}..remove(selfId));
  String name(String id) => id == selfId ? 'ME' : archive.byId[id]!.name;
  final out = <String, ReconcileInput>{};
  for (final MapEntry(key: pair, value: rows) in pairs.entries) {
    final [a, b] = pair.split('|');
    final lines = ['两个人：', for (final id in [a, b]) id == selfId ? '- ME：用户本人' : '- ${archive.byId[id]!.describe}'];
    if (a == selfId || b == selfId) {
      final toMe = archive.byId[a == selfId ? b : a]!.toMe;
      lines.add('用户自己说的和这个人的关系：${toMe.isEmpty ? '没填' : toMe.join('、')}');
    } else {
      final user = archive.userPairs[pair];
      lines.add('用户自己标的这两人的关系：${user == null ? '没标' : [for (final u in user) u.text(name)].join('、')}');
    }
    lines.add('证据：');
    final evidence = <String, String>{};
    for (final (i, r) in rows.indexed) {
      final key = 'e${i + 1}', type = r['type'] as String, resolve = (r['resolve'] as String).trim();
      evidence[key] = r['id'] as String;
      final arrow = r['directed'] == 1 ? '${name(r['a'] as String)}→${name(r['b'] as String)}' : '${name(r['a'] as String)}—${name(r['b'] as String)}';
      lines.add('[$key] ${r['record_date']} ${type == 'stated_relation' ? 'stated' : type} ${r['category']}「${r['label']}」$arrow '
          '原文：「${r['quote']}」 指代：${resolve.isEmpty ? '无' : resolve}');
    }
    out[pair] = ReconcileInput(pair, lines.join('\n'), evidence);
  }
  return out;
}

/// 核对结论（证据编号已换成 ai_relations.id）。
typedef ReconcileResult = ({
  String label,
  String category,
  String basis,
  String status,
  String confidence,
  List<String> supported,
  List<Map<String, String>> rejected,
  String userConflict,
  String summary,
});

const _bases = {'stated', 'user', 'inferred'}, _statuses = {'current', 'past', 'unknown'}, _levels = {'high', 'medium', 'low'};

/// 结构不对（relation 缺字段、枚举不对）返回错误要返修；证据编号对不上的条目丢掉。代码再执行两条规则：
/// 没有成立的证据、又不是依据用户资料时，分类记 none（不进图谱）；证据不到两条或全靠推断时，把握最多 medium。
({ReconcileResult? result, List<String> structural}) checkReconcile(Object? raw, ReconcileInput input) {
  final rel = raw is Map ? raw['relation'] : null;
  if (raw is! Map || rel is! Map) return (result: null, structural: const ['顶层应是 {"relation": {...}, "supported": [...], ...}']);
  final label = rel['label'] is String ? (rel['label'] as String).trim() : '';
  final errors = [
    if (label.isEmpty) 'relation.label 不能为空',
    if (!relationCategories.contains(rel['category']) && rel['category'] != 'none') 'relation.category 不在列表里',
    if (!_bases.contains(rel['basis'])) 'relation.basis 不是 stated / user / inferred',
    if (!_statuses.contains(rel['status'])) 'relation.status 不是 current / past / unknown',
    if (!_levels.contains(rel['confidence'])) 'relation.confidence 不是 high / medium / low',
  ];
  if (errors.isNotEmpty) return (result: null, structural: errors);
  final rejected = <Map<String, String>>[], gone = <String>{};
  for (final r in raw['rejected'] is List ? raw['rejected'] as List : const []) {
    final id = r is Map ? input.evidence[refOf(r['id'], prefix: 'e')] : null;
    if (id != null && gone.add(id)) rejected.add({'id': id, 'reason': r['reason'] is String ? (r['reason'] as String).trim() : ''});
  }
  final supported = <String>[
    for (final k in {...(raw['supported'] is List ? raw['supported'] as List : const [])})
      if (input.evidence[refOf(k, prefix: 'e')] case final id? when !gone.contains(id)) id,
  ];
  final basis = rel['basis'] as String;
  var confidence = rel['confidence'] as String;
  if (confidence == 'high' && basis != 'user' && (supported.length < 2 || basis == 'inferred')) confidence = 'medium';
  String text(Object? x) => x is String ? x.trim() : '';
  return (
    result: (
      label: label,
      category: supported.isEmpty && basis != 'user' ? 'none' : rel['category'] as String,
      basis: basis,
      status: rel['status'] as String,
      confidence: confidence,
      supported: supported,
      rejected: rejected,
      userConflict: text(raw['user_conflict']),
      summary: text(raw['summary']),
    ),
    structural: const [],
  );
}

/// 几次核对的多数：分类出现最多的（一样多取先出现的），结论取多数里的第一份；[votes] 是每次的分类与说法（存进 votes_json）。
({ReconcileResult result, List<Map<String, String>> votes}) majorityOf(List<ReconcileResult> runs) {
  final count = <String, int>{};
  for (final r in runs) {
    count[r.category] = (count[r.category] ?? 0) + 1;
  }
  final top = runs.map((r) => r.category).reduce((x, y) => count[y]! > count[x]! ? y : x);
  return (result: runs.firstWhere((r) => r.category == top), votes: [for (final r in runs) {'category': r.category, 'label': r.label}]);
}
