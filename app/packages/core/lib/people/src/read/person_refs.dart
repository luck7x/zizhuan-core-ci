// 人物引用（docs/day-layer-plan.md §4.8）：别的模块（一天整理）记下"某张卡里的这个人"，读取时解析成当前身份。
// 引用指向某张卡的卡级人物结果里的一个对象：selectors 是那一行的定位签名，跨重建稳定（确认、换人后仍在同一对象上）。
// 解析顺序：拒绝优先 → 按签名找唯一对象 → 歧义不任选 → 找不到不算"不是人"。没有 selectors 的旧引用（全天整理 v1）沿用 v1 的规则。
import 'dart:convert';

import '../../../infra/src/db/store.dart';
import '../domain/identity.dart';

class CardPersonRef {
  const CardPersonRef({required this.card, this.cardRevision, this.selectors = const [], this.personId, this.pending, required this.surface});
  final String card;
  final int? cardRevision; // v1 引用没有
  final List<String> selectors; // v1 引用为空
  final String? personId, pending; // 写下引用时的身份：已确认的人或待确认键（二选一）
  final String surface;

  Map<String, Object?> toJson() => {
        'card': card,
        'card_revision': ?cardRevision,
        if (selectors.isNotEmpty) 'selectors': selectors,
        'person_id': ?personId,
        'pending': ?pending,
        'surface': surface,
      };

  /// 新格式（[strict]：必须带 card_revision 与 selectors）或 v1 的 `{card, person_id | pending, surface}`；不合格 → null。
  static CardPersonRef? parse(Object? v, {bool strict = false}) {
    if (v is! Map) return null;
    final card = v['card'], rev = v['card_revision'], sel = v['selectors'], person = v['person_id'], pending = v['pending'], surface = v['surface'];
    if (card is! String || card.isEmpty || surface is! String || surface.trim().isEmpty) return null;
    if ((person is String && person.isNotEmpty) == (pending is String && pending.isNotEmpty)) return null;
    if (person != null && person is! String || pending != null && pending is! String) return null;
    if (rev != null && (rev is! int || rev < 1)) return null;
    if (sel != null && (sel is! List || sel.isEmpty || sel.any((x) => x is! String || x.isEmpty))) return null;
    if (strict && (rev == null || sel == null)) return null;
    return CardPersonRef(card: card, cardRevision: rev as int?, selectors: sel == null ? const [] : ([...(sel as List).cast<String>()]..sort()),
        personId: person as String?, pending: pending as String?, surface: surface);
  }

  /// 去重用：同一张卡的同一个对象。
  String get identity => selectors.isEmpty ? '$card|${personId ?? 'pending:$pending'}' : '$card|${selectors.join(',')}';
}

/// 解析结果：[personId] 非空 = 连到这个人（合并链最终人物）；否则只显示 [text]（待确认、歧义、暂时找不到）。整个为 null = 去掉（不是人 / v1 引用都找不到）。
typedef ResolvedPersonRef = ({String? personId, String text});

/// 一组引用（同一个人在几张卡里的出处）解析成当前身份；都没有 → null。
/// 新格式的组：取第一个连到人的，都没连到人时取第一个能显示的。v1 的组（全都没有 selectors）：与 v1 相同，取第一个能显示的。
Future<List<ResolvedPersonRef?>> resolvePersonRefGroups(Store s, List<List<CardPersonRef>> groups) async {
  final cards = {for (final g in groups) for (final r in g) r.card}.toList();
  final rows = <String, List<Row>>{};
  if (cards.isNotEmpty) {
    for (final r in await s.q(
        'SELECT m.card_id, m.person_id, m.pending_key, m.surface, m.selectors FROM card_people m JOIN cards c ON c.id = m.card_id AND m.card_revision = c.revision '
        'WHERE c.deleted_utc_ms IS NULL AND m.card_id IN (${List.filled(cards.length, '?').join(',')}) ORDER BY m.rowid',
        cards)) {
      rows.putIfAbsent(r['card_id'] as String, () => []).add(r);
    }
  }
  final merged = {for (final r in await s.q('SELECT id, merged_into FROM people')) r['id'] as String: r['merged_into'] as String?};
  String? head(String? id) {
    for (var i = 0; id != null && i < 16; i++) {
      if (!merged.containsKey(id)) return null;
      final next = merged[id];
      if (next == null) return id;
      id = next;
    }
    return null;
  }

  final rejected = {for (final r in await s.q("SELECT rule_key FROM rejection_rules WHERE kind='not_a_person' AND revoked_utc_ms IS NULL")) r['rule_key'] as String};

  ResolvedPersonRef? one(CardPersonRef ref) {
    if (rejected.contains(normalizePersonText(ref.surface))) return null; // 拒绝优先
    final ms = rows[ref.card] ?? const <Row>[];
    if (ref.selectors.isNotEmpty) {
      final hit = ms.where((m) => ref.selectors.any(_selectors(m).contains)).toList();
      final who = {for (final m in hit) m['person_id'] == null ? 'pending:${m['pending_key']}' : 'person:${head(m['person_id'] as String?)}'};
      if (who.length == 1) {
        final m = hit.first, pid = head(m['person_id'] as String?);
        if (pid != null) return (personId: pid, text: ref.surface);
      }
      return (personId: null, text: ref.surface); // 待确认、歧义、找不到：只显示称呼
    }
    // v1 引用：同一个人 → 同一个待确认 → 同称呼且已确认（同称呼多人时不任选）；都找不到 → 不显示
    final pid = head(ref.personId);
    if (pid != null && ms.any((m) => head(m['person_id'] as String?) == pid)) return (personId: pid, text: ref.surface);
    if (ref.pending != null && ms.any((m) => m['pending_key'] == ref.pending)) return (personId: null, text: ref.surface);
    final named = {for (final m in ms) if (m['surface'] == ref.surface && head(m['person_id'] as String?) != null) head(m['person_id'] as String?)!};
    if (named.length == 1) return (personId: named.single, text: ref.surface);
    if (named.length > 1) return (personId: null, text: ref.surface);
    return null;
  }

  return [
    for (final g in groups)
      () {
        final v1 = g.every((r) => r.selectors.isEmpty);
        ResolvedPersonRef? shown;
        for (final r in g) {
          final x = one(r);
          if (x?.personId != null || (v1 && x != null)) return x;
          shown ??= x;
        }
        return shown;
      }(),
  ];
}

List<String> _selectors(Row m) => [for (final x in jsonDecode(m['selectors'] as String) as List) if (x is String) x];

/// 人工选定的人：按合并链取最终人物；不存在 → null。
Future<Map<String, String?>> finalPersonIds(Store s, Iterable<String> ids) async {
  final want = ids.toSet();
  if (want.isEmpty) return {};
  final merged = {for (final r in await s.q('SELECT id, merged_into FROM people')) r['id'] as String: r['merged_into'] as String?};
  String? head(String id) {
    String? at = id;
    for (var i = 0; at != null && i < 16; i++) {
      if (!merged.containsKey(at)) return null;
      final next = merged[at];
      if (next == null) return at;
      at = next;
    }
    return null;
  }

  return {for (final id in want) id: head(id)};
}
