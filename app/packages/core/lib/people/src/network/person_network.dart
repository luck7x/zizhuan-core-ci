// 人与人之间的关系网（2026-12-14；v27 起见 docs/autobiography-plan.md §7.2 N4）。一对人只有一个说法 [PairLink]：你标的（user_relations）→
// 日记里写出来的（pair_stories.label）→ 圈子的 bond → 两人都在场 [oftenTogether] 次以上写"常一起"；四样都带着，全部归到合并后的人。
// "我"（is_self）不进这张网。每人的网络指标在本地算，不调用模型。
// 指标依据见 docs/person-network-plan.md §3：只是一起被提到的不算相连（实验里"妈妈和小张同卡被提到"算出了假桥），
// 说得出关系、或两人都在场的同卡才算相连。
import 'dart:convert';
import 'dart:math' as math;

import '../../../infra/src/db/store.dart';
import '../ai/person_network_assets.dart' show peopleWebPromptVersion;
import '../knowledge/archive.dart' show UserPairRelation, UserPairText, pairKeyOf, userRelationName;
import '../read/current_people.dart';
import 'circles.dart';
import 'pair_edit.dart' show readPairWords;

/// 两人都在场的卡片到这么多张，才画"常一起"的淡线。
const oftenTogether = 3;

/// 线的画法：说得出来的实线；看得出来、没人明说的虚线；只是常一起的淡线。
enum PairLine { solid, dashed, faint }

/// 一对人之间现在的说法（[a] < [b]，合并后的人物 id）。
class PairLink {
  const PairLink({required this.a, required this.b, required this.label, required this.line, this.mine = '', this.labels = const [], this.own = false, this.said = 0, this.bond = '', this.circle = '',
      this.told = '', this.how = '', this.now = '', this.tone = 'plain', this.story = '', this.cards = const [], this.last, this.together = 0, this.web = false});
  final String a, b, label; // label：写在线上的字
  final PairLine line;
  final String mine; // 你标的（"老王 是 小张 的老师"；几个的用顿号并在一起），没标为空
  final List<String> labels; // 你标的，一个个的
  final bool own; // 来龙去脉是你自己写的（AI 不改）
  final int said; // 你说过几句关于他们俩的
  final String bond, circle; // 同在哪个圈子、那里的人互相叫什么
  final String told, how, now, tone, story; // 日记里写出来的：叫什么、怎么看出来的（said / event / sense）、现在怎么样、好坏（good / mixed / bad / plain）、来龙去脉
  final List<String> cards; // 依据的卡片（去重，按时间）
  final String? last; // 最近一件事的日期
  final int together; // 两人都在场的卡片数
  final bool web; // AI 看了全部人的资料主动连上的（people_web.dart），[story] 是凭什么
  String get id => '$a|$b';
  String other(String id) => id == a ? b : a;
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
  PersonNetwork._(this.names, this.links, this.circles, this.cooccur, this.together, this.adj, this._metrics);
  final Map<String, String> names; // 合并后的人物 id → 显示名（不含"我"）
  final List<PairLink> links; // 每一对说得出关系（或常一起）的人
  final List<Circle> circles;
  final Map<(String, String), List<String>> cooccur; // 一对人（id 按序）→ 同时出现的卡片 id
  final Map<(String, String), int> together; // 一对人 → 两人都在场的卡片数
  final Map<String, Set<String>> adj;
  final Map<String, PersonMetrics> _metrics;
  PersonMetrics? metrics(String personId) => _metrics[personId];
  late final _byId = {for (final l in links) l.id: l};
  List<PairLink> linksOf(String personId) => [for (final l in links) if (l.a == personId || l.b == personId) l];
  PairLink? between(String x, String y) => _byId[pairKeyOf(x, y)];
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
  final circles = await readCircles(s);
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
  final links = await _readLinks(s, canon, names, circles, together);
  final adj = <String, Set<String>>{};
  void link(String x, String y) {
    adj.putIfAbsent(x, () => {}).add(y);
    adj.putIfAbsent(y, () => {}).add(x);
  }

  for (final l in links) {
    link(l.a, l.b);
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
  return PersonNetwork._(names, links, circles, cooccur, together, adj, metrics);
}

/// 每一对人的说法（次序见文件头）。
Future<List<PairLink>> _readLinks(Store s, Map<String, String> canon, Map<String, String> names, List<Circle> circles, Map<(String, String), int> together) async {
  String? pairOfRow(Row r) {
    final a = canon[r['a_person_id']] ?? r['a_person_id'] as String, b = canon[r['b_person_id']] ?? r['b_person_id'] as String;
    return a == b || !names.containsKey(a) || !names.containsKey(b) ? null : pairKeyOf(a, b);
  }

  final mine = <String, List<({String name, String text})>>{};
  for (final r in await s.q("SELECT a_person_id, b_person_id, kind, directed, period, label FROM user_relations WHERE state = 'active' ORDER BY created_utc_ms")) {
    final pair = pairOfRow(r);
    if (pair == null) continue;
    final UserPairRelation u = (a: canon[r['a_person_id']]!, b: canon[r['b_person_id']]!, name: userRelationName(r), directed: r['directed'] == 1);
    (mine[pair] ??= []).add((name: u.name, text: u.directed ? u.text((id) => names[id]!) : u.name));
  }
  final cardOf = {
    for (final r in await s.q("SELECT n.id, n.card_id, c.record_date FROM notes n JOIN cards c ON c.id = n.card_id AND c.deleted_utc_ms IS NULL "
        "WHERE n.about IN ('pair', 'event') AND n.revoked_utc_ms IS NULL ORDER BY c.record_date, c.input_utc_ms, n.rowid"))
      r['id'] as String: (card: r['card_id'] as String, date: r['record_date'] as String),
  };
  final told = {
    for (final r in await s.q("SELECT * FROM pair_stories WHERE label <> ''"))
      ?pairOfRow(r): (row: r, at: [for (final id in (jsonDecode(r['note_ids_json'] as String) as List).cast<String>()) ?cardOf[id]]),
  };
  final bonds = <String, Circle>{};
  for (final c in circles.where((c) => c.bond.isNotEmpty)) {
    final ids = [for (final id in c.members) if (names.containsKey(id)) id];
    for (var i = 0; i < ids.length; i++) {
      for (var j = i + 1; j < ids.length; j++) {
        bonds.putIfAbsent(pairKeyOf(ids[i], ids[j]), () => c);
      }
    }
  }
  final words = {for (final MapEntry(:key, :value) in (await readPairWords(s, canon: canon)).entries) if (key.split('|').every(names.containsKey)) key: value};
  final often = {for (final MapEntry(:key, :value) in together.entries) if (value >= oftenTogether) pairKeyOf(key.$1, key.$2)};
  return [
    for (final pair in ({...mine.keys, ...words.keys, ...told.keys, ...bonds.keys, ...often}.toList()..sort()))
      () {
        final [a, b] = pair.split('|');
        final u = mine[pair], t = told[pair], c = bonds[pair], row = t?.row, w = words[pair];
        final dates = [...?t?.at.map((x) => x.date)]..sort();
        return PairLink(
          a: a,
          b: b,
          label: u != null ? {for (final x in u) x.name}.join('、') : _short(row?['label'] as String?, names[a]!, names[b]!) ?? c?.bond ?? (w != null ? '认识' : '常一起'),
          line: u == null && row != null && row['how'] == 'sense'
              ? PairLine.dashed
              : u == null && row == null && c == null && w == null
                  ? PairLine.faint
                  : PairLine.solid,
          mine: u == null ? '' : {for (final x in u) x.text}.join('、'),
          labels: [for (final x in {for (final x in u ?? const <({String name, String text})>[]) x.name}) x],
          own: (w?.story ?? '').isNotEmpty,
          said: w?.says.length ?? 0,
          bond: c?.bond ?? '',
          circle: c?.name ?? '',
          told: row?['label'] as String? ?? '',
          how: row?['how'] as String? ?? '',
          now: row?['now'] as String? ?? '',
          tone: row?['tone'] as String? ?? 'plain',
          story: (w?.story ?? '').isNotEmpty ? w!.story : row?['story'] as String? ?? '',
          cards: {...?t?.at.map((x) => x.card)}.toList(),
          last: dates.lastOrNull,
          together: together[pairOf(a, b)] ?? 0,
          web: row?['prompt_version'] == peopleWebPromptVersion,
        );
      }(),
  ];
}

/// 0.9 以前写的说法里可能带着两个人的名字（"某某追某某"）：线两头已经写着是谁了，去掉；去得只剩一个字的先照原样，等重写。
String? _short(String? label, String a, String b) {
  if (label == null) return null;
  final t = label.replaceAll(a, '').replaceAll(b, '').trim();
  return t.length < 2 ? label : t;
}

/// 一对人之间记下的每一件事（按时间，点一条线时给用户看原话）。
typedef PairNote = ({String id, String cardId, String date, String text, String quote});

Future<List<PairNote>> readPairNotes(Store s, String x, String y) async {
  final canon = await canonicalPeople(s), pair = pairKeyOf(x, y);
  return [
    for (final r in await s.q("SELECT n.id, n.card_id, n.a_person_id, n.b_person_id, n.text, n.quote, c.record_date FROM notes n "
        "JOIN cards c ON c.id = n.card_id AND c.deleted_utc_ms IS NULL WHERE n.about = 'pair' AND n.revoked_utc_ms IS NULL "
        'ORDER BY c.record_date, c.input_utc_ms, n.rowid'))
      if (pairKeyOf(canon[r['a_person_id']] ?? r['a_person_id'] as String, canon[r['b_person_id']] ?? r['b_person_id'] as String) == pair)
        (id: r['id'] as String, cardId: r['card_id'] as String, date: r['record_date'] as String, text: r['text'] as String, quote: r['quote'] as String),
  ];
}
