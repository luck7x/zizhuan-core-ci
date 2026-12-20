// "他 / 她和资料线索"的输出核对（docs/person-views-plan.md §3、§2）：只有顶层结构不对才算不合格（返修一次）；单条对不上就丢掉，
// 不影响别的条目——这一步出错不能拖累认人、关系和画像。
import '../domain/model_refs.dart';
import '../domain/pronouns.dart';
import 'pronoun_input.dart';

/// 一个代词：位置、写的字、指档案里的人（人物 id）或这一天的新人物（写法）、依据。
typedef PronounRef = ({int at, String written, String? personId, String name, String note});

/// 一条资料线索：这张卡里认出时的写法、性别（男 / 女）或和"我"的关系（叫法）、原文依据。
typedef ProfileHint = ({String surface, String field, String value, String quote});

const _genders = {'male': '男', 'female': '女', '男': '男', '女': '女'};

String _bare(String s) => s.replaceAll(RegExp(r'\s'), '');

({Map<String, List<PronounRef>> pronouns, Map<String, List<ProfileHint>> profile, List<String> structural}) checkDayPronouns(
    Object? raw, PronounInput input) {
  final pronouns = <String, List<PronounRef>>{}, profile = <String, List<ProfileHint>>{};
  if (raw is! Map || raw['cards'] is! List) return (pronouns: pronouns, profile: profile, structural: const ['顶层应是 {"cards": [...]}']);
  final byKey = {for (final c in input.cards) c.key: c}, archive = input.archive, fresh = input.fresh;
  // 名字或别名 → 档案里的人（模型有时不写编号、直接写名字）
  final byName = <String, String>{};
  for (final p in archive.people) {
    for (final n in [p.name, ...p.aliases]) {
      byName.putIfAbsent(n, () => p.id);
    }
  }
  String? personOf(String ref) => archive.byKey[refOf(ref)]?.id ?? byName[ref];
  for (final item in raw['cards'] as List) {
    if (item is! Map) continue;
    final c = byKey[item['card']];
    if (c == null || pronouns.containsKey(c.id)) continue;
    final refs = pronouns[c.id] = [];
    final items = [for (final p in item['pronouns'] is List ? item['pronouns'] as List : const []) if (p is Map) p];
    for (final MapEntry(key: at, value: p) in locatePronouns(c.text, items).entries) {
      final ref = p['ref'] is String ? (p['ref'] as String).trim() : '', note = p['note'] is String ? (p['note'] as String).trim() : '';
      if (ref.isEmpty) continue;
      final person = personOf(ref);
      if (person != null) {
        refs.add((at: at, written: c.text[at], personId: person, name: '', note: note));
      } else if (fresh.contains(ref)) {
        refs.add((at: at, written: c.text[at], personId: null, name: ref, note: note));
      }
    }
    refs.sort((a, b) => a.at - b.at);
    final hints = profile[c.id] = [], seen = <String>{};
    for (final h in item['profile'] is List ? item['profile'] as List : const []) {
      if (h is! Map) continue;
      final name = h['name'] is String ? (h['name'] as String).trim() : '', quote = h['quote'] is String ? stripPronounNotes(h['quote'] as String).trim() : '';
      final value = h['value'] is String ? (h['value'] as String).trim() : '', field = h['field'];
      // 写法：这张卡里认出的写法；写的是档案里那个人的名字时换成 TA 在这张卡里的写法
      var surface = c.surfaces.containsKey(name) ? name : null;
      if (surface == null) {
        final id = personOf(name);
        surface = [for (final MapEntry(:key, :value) in c.surfaces.entries) if (value != null && value == id) key].firstOrNull;
      }
      if (surface == null || quote.isEmpty || !_bare(c.text).contains(_bare(quote))) continue;
      final known = c.surfaces[surface] == null ? null : archive.byId[c.surfaces[surface]];
      String? v;
      if (field == 'gender') {
        v = _genders[value];
        if (known != null && known.gender.isNotEmpty) v = null; // 已经有的不再建议
      } else if (field == 'to_me') {
        v = value.isEmpty || value.length > 12 ? null : value;
        if (known != null && known.toMe.isNotEmpty) v = null;
      }
      if (v == null || !seen.add('$surface|$field')) continue;
      hints.add((surface: surface, field: field as String, value: v, quote: quote));
    }
  }
  return (pronouns: pronouns, profile: profile, structural: const []);
}
