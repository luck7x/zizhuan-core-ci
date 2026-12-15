// 人与人之间的关系网（2026-12-14；v23 起边是按对核对后的结论，docs/person-knowledge-plan.md §4）：核对后的关系（relation_beliefs，
// 几次核对全部一致、分类不是 none、把握不是 low 的）+ 同一张卡里出现（card_people），全部归到合并后的人；每人的网络指标在本地算，不调用模型。
// 几次核对不一致、又还没被用户标过的一对人放进 [PersonNetwork.questions]，交给用户确认（v24）。
// "我"（is_self）不进这张网：和"我"的核对结论单独放在 [PersonNetwork.toMe]；用户自己建的关系（user_relations）另有读取。
// 指标依据见 docs/person-network-plan.md §3：只是一起被提到的不算相连（实验里"妈妈和小张同卡被提到"算出了假桥），
// 有核对后的关系、或两人都在场的同卡才算相连。
import 'dart:convert';
import 'dart:math' as math;

import '../../../infra/src/db/store.dart';
import '../domain/belief_votes.dart';
import '../knowledge/archive.dart' show pairKeyOf;
import '../read/current_people.dart';

/// 核对后的一对人的关系（relation_beliefs 一行）。
class NetworkEdge {
  const NetworkEdge({required this.id, required this.a, required this.b, required this.label, required this.category, required this.basis,
      required this.status, required this.confidence, required this.summary, required this.userConflict, required this.evidence, required this.cards,
      this.settled = true, this.proposal});
  final String id; // pair_key（"不对"按它划掉）
  final String a, b; // 合并后的人物 id（和"我"的一条里有一端是"我"）
  final String label, category, basis, status, confidence, summary, userConflict;
  final List<String> evidence; // 支持它的证据（ai_relations.id，没被划掉、卡片还在的）
  final List<String> cards; // 这些证据所在的卡片（去重，按时间）
  final bool settled; // 几次核对全部一致（v24 之前只核对过一次的也算）
  final ({String category, String label})? proposal; // 没定时最该问用户的说法
}

class PersonMetrics {
  const PersonMetrics({required this.neighbors, required this.bridges, required this.clustering, required this.tie, required this.tieRank,
      required this.cards, required this.together, required this.first, required this.last});
  final Set<String> neighbors; // 关系网里直接相连的人
  final int bridges; // 邻居里两两不相连的对数（Burt 的中介机会）
  final double? clustering; // 邻居两两相连的比例；邻居不到两人时为 null
  final double tie; // 和"我"的关系强度：在场 1、被提到 0.5，按距今天数衰减（90 天）
  final int tieRank; // 在所有人里的排名（1 最强）
  final int cards, together; // 出现在几张卡里、其中在场几次
  final String? first, last; // 第一次、最近一次出现的日期
  int get degree => neighbors.length;
}

class PersonNetwork {
  PersonNetwork._(this.names, this.edges, this.toMe, this.questions, this.cooccur, this.together, this.adj, this._metrics);
  final Map<String, String> names; // 合并后的人物 id → 显示名（不含"我"）
  final List<NetworkEdge> edges; // 人与人之间的（不含"我"）
  final Map<String, NetworkEdge> toMe; // 人物 id → 和"我"的核对结论（定了的；分类为 none 的也在，可能带着与用户资料不一致的提示）
  final List<NetworkEdge> questions; // 几次核对不一致、用户还没标过的一对人（含和"我"的），按 [NetworkEdge.proposal] 问用户
  final Map<(String, String), List<String>> cooccur; // 一对人（id 按序）→ 同时出现的卡片 id
  final Map<(String, String), int> together; // 一对人 → 两人都在场的卡片数
  final Map<String, Set<String>> adj;
  final Map<String, PersonMetrics> _metrics;
  PersonMetrics? metrics(String personId) => _metrics[personId];
  List<NetworkEdge> edgesOf(String personId) => [for (final e in edges) if (e.a == personId || e.b == personId) e];
  NetworkEdge? between(String x, String y) => edges.where((e) => (e.a == x && e.b == y) || (e.a == y && e.b == x)).firstOrNull;
}

(String, String) pairOf(String x, String y) => x.compareTo(y) < 0 ? (x, y) : (y, x);

/// 合并链：人物 id → 最终归到的 id（最多走 16 步，防环）。
Future<Map<String, String>> canonicalPeople(Store s) async {
  final into = {for (final r in await s.q('SELECT id, merged_into FROM people')) r['id'] as String: r['merged_into'] as String?};
  String resolve(String id) {
    var at = id;
    for (var i = 0; i < 16; i++) {
      final next = into[at];
      if (next == null) return at;
      at = next;
    }
    return at;
  }

  return {for (final id in into.keys) id: resolve(id)};
}

/// 读整张网并算好每人的指标。[today]：今天的逻辑日 YYYY-MM-DD（关系强度的时间衰减从这天算）。
Future<PersonNetwork> readNetwork(Store s, {required String today}) async {
  final canon = await canonicalPeople(s);
  final names = <String, String>{};
  for (final r in await s.q('SELECT id, display_name FROM people WHERE merged_into IS NULL AND is_self = 0')) {
    names[r['id'] as String] = r['display_name'] as String;
  }
  // 每张卡里的人（合并后）：在场优先于被提到
  final byCard = <String, Map<String, String>>{}, dateOf = <String, String>{};
  for (final r in await s.q('SELECT m.card_id, m.person_id, m.role, c.record_date FROM $currentPeopleSql WHERE m.person_id IS NOT NULL')) {
    final id = canon[r['person_id'] as String] ?? r['person_id'] as String;
    if (!names.containsKey(id)) continue; // "我"、已归档到不在名单里的
    final card = r['card_id'] as String, roles = byCard.putIfAbsent(card, () => {});
    dateOf[card] = r['record_date'] as String;
    if (roles[id] != 'participant') roles[id] = r['role'] as String;
  }
  final cooccur = <(String, String), List<String>>{}, together = <(String, String), int>{};
  for (final MapEntry(key: card, value: roles) in byCard.entries) {
    final ids = roles.keys.toList()..sort();
    for (var i = 0; i < ids.length; i++) {
      for (var j = i + 1; j < ids.length; j++) {
        final k = (ids[i], ids[j]);
        cooccur.putIfAbsent(k, () => []).add(card);
        if (roles[ids[i]] == 'participant' && roles[ids[j]] == 'participant') together[k] = (together[k] ?? 0) + 1;
      }
    }
  }
  // 核对后的结论：支持的证据只算没被划掉、卡片还在的
  final cardOf = {
    for (final r in await s.q('SELECT r.id, r.card_id FROM ai_relations r JOIN cards c ON c.id = r.card_id AND c.deleted_utc_ms IS NULL '
        'WHERE r.revoked_utc_ms IS NULL ORDER BY c.record_date, c.input_utc_ms, r.rowid'))
      r['id'] as String: r['card_id'] as String,
  };
  final self = (await s.q('SELECT id FROM people WHERE is_self = 1')).firstOrNull?['id'] as String?;
  final userPairs = {
    for (final r in await s.q("SELECT a_person_id, b_person_id FROM user_relations WHERE state = 'active'"))
      pairKeyOf(canon[r['a_person_id']] ?? r['a_person_id'] as String, canon[r['b_person_id']] ?? r['b_person_id'] as String),
  };
  final edges = <NetworkEdge>[], toMe = <String, NetworkEdge>{}, questions = <NetworkEdge>[];
  for (final r in await s.q('SELECT * FROM relation_beliefs ORDER BY pair_key')) {
    final a = canon[r['a_person_id'] as String] ?? r['a_person_id'] as String, b = canon[r['b_person_id'] as String] ?? r['b_person_id'] as String;
    final me = a == self || b == self, other = a == self ? b : a;
    if (a == b || !(me ? names.containsKey(other) : names.containsKey(a) && names.containsKey(b))) continue;
    final evidence = [for (final id in (jsonDecode(r['supported_json'] as String) as List).cast<String>()) if (cardOf.containsKey(id)) id];
    final votes = readVotes(r['votes_json'] as String);
    final e = NetworkEdge(id: r['pair_key'] as String, a: a, b: b, label: r['label'] as String, category: r['category'] as String,
        basis: r['basis'] as String, status: r['status'] as String, confidence: r['confidence'] as String, summary: r['summary'] as String,
        userConflict: r['user_conflict'] as String, evidence: evidence, cards: {for (final id in evidence) cardOf[id]!}.toList(),
        settled: votes.settled, proposal: votes.proposal);
    if (!e.settled) {
      if (e.proposal != null && !userPairs.contains(pairKeyOf(a, b))) questions.add(e);
    } else if (me) {
      toMe[other] = e;
    } else if (e.category != 'none' && e.confidence != 'low') {
      edges.add(e);
    }
  }
  final adj = <String, Set<String>>{};
  void link(String x, String y) {
    adj.putIfAbsent(x, () => {}).add(y);
    adj.putIfAbsent(y, () => {}).add(x);
  }

  for (final e in edges) {
    link(e.a, e.b);
  }
  for (final (x, y) in together.keys) {
    link(x, y);
  }
  // 和"我"的关系强度
  final now = DateTime.parse('${today}T00:00:00Z');
  final tie = <String, double>{}, cards = <String, int>{}, withMe = <String, int>{}, first = <String, String>{}, last = <String, String>{};
  for (final MapEntry(key: card, value: roles) in byCard.entries) {
    final date = dateOf[card]!, days = math.max(0, now.difference(DateTime.parse('${date}T00:00:00Z')).inDays);
    for (final MapEntry(key: id, value: role) in roles.entries) {
      tie[id] = (tie[id] ?? 0) + (role == 'participant' ? 1.0 : 0.5) * math.exp(-days / 90);
      cards[id] = (cards[id] ?? 0) + 1;
      if (role == 'participant') withMe[id] = (withMe[id] ?? 0) + 1;
      if (first[id] == null || date.compareTo(first[id]!) < 0) first[id] = date;
      if (last[id] == null || date.compareTo(last[id]!) > 0) last[id] = date;
    }
  }
  final ranked = tie.keys.toList()..sort((x, y) => tie[y]!.compareTo(tie[x]!));
  final rank = {for (final (i, id) in ranked.indexed) id: i + 1};
  final metrics = <String, PersonMetrics>{};
  for (final id in names.keys) {
    final nb = adj[id] ?? <String>{}, list = nb.toList();
    var pairs = 0, linked = 0;
    for (var i = 0; i < list.length; i++) {
      for (var j = i + 1; j < list.length; j++) {
        pairs++;
        if (adj[list[i]]?.contains(list[j]) ?? false) linked++;
      }
    }
    metrics[id] = PersonMetrics(neighbors: nb, bridges: pairs - linked, clustering: pairs == 0 ? null : linked / pairs,
        tie: tie[id] ?? 0, tieRank: rank[id] ?? names.length, cards: cards[id] ?? 0, together: withMe[id] ?? 0, first: first[id], last: last[id]);
  }
  return PersonNetwork._(names, edges, toMe, questions, cooccur, together, adj, metrics);
}
