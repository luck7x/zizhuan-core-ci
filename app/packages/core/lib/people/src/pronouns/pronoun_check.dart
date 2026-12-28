// "他 / 她和资料线索"的输出核对（docs/understand-once-plan.md ①）：程序在原文里放好编号，模型一号不漏地填。漏了的号列出来补问一次；
// 说不清的记成"不确定"，不替它猜。资料线索单条对不上就丢掉。顶层结构不对才算不合格（返修一次）。
import '../domain/model_refs.dart';
import '../domain/pronouns.dart';
import 'pronoun_input.dart';

/// 一个代词：位置、写的字、指档案里的人（人物 id），或名字：新人物、称呼、几个人（"苏雨、林晓"），[pronounNobody]、[pronounUnsure]；依据。
typedef PronounRef = ({int at, String written, String? personId, String name, String note});

/// 一条资料线索：这张卡里认出时的写法、性别（男 / 女）或和"我"的关系（叫法）、原文依据。
typedef ProfileHint = ({String surface, String field, String value, String quote});

const _genders = {'male': '男', 'female': '女', '男': '男', '女': '女'};

/// 看得出性别的称谓。模型爱拿"他"当依据，原文里没有这些字的不算。
final _titled = RegExp('[男女哥弟姐妹叔伯姨姑舅婶嫂爸妈爷奶公婆爹娘]|先生|女士|小姐|太太|老婆|媳妇|丈夫|妻子');

String _bare(String s) => s.replaceAll(RegExp(r'\s'), '');

/// [missing]：没填的编号（补问用）。[had]：上一次已经填好的，和这次的合在一起。
({Map<String, List<PronounRef>> pronouns, Map<String, List<ProfileHint>> profile, List<String> structural, List<int> missing}) checkDayPronouns(
    Object? raw, PronounInput input, {Object? had}) {
  final pronouns = <String, List<PronounRef>>{for (final c in input.cards) c.id: []}, profile = <String, List<ProfileHint>>{for (final c in input.cards) c.id: []};
  if (raw is! Map || raw['who'] is! List) {
    return (pronouns: pronouns, profile: profile, structural: const ['顶层应是 {"talk": [...], "who": [{"n": 1, "ref": "P1"}, ...], "profile": [...]}'], missing: const []);
  }
  final archive = input.archive, fresh = input.fresh, all = _bare(input.cards.map((c) => c.text).join('\n'));
  // 名字或别名 → 档案里的人（模型有时不写编号、直接写名字）
  final byName = <String, String>{};
  for (final p in archive.people) {
    for (final n in [p.name, ...p.aliases]) {
      byName.putIfAbsent(n, () => p.id);
    }
  }
  String? personOf(String ref) => archive.byKey[refOf(ref)]?.id ?? byName[ref];

  /// 指谁：档案里的一个人，或一个名字；说不清的是 [pronounUnsure]
  (String?, String) who(String ref) {
    final parts = {for (final x in ref.split(RegExp('[、,，/]'))) if (x.trim() case final t when t.isNotEmpty && t != '我') t};
    if (parts.isEmpty || parts.any((x) => x == '?' || x == '？')) return (null, pronounUnsure);
    if (parts.any((x) => x.toLowerCase() == 'x')) return (null, parts.length == 1 ? pronounNobody : pronounUnsure);
    if (parts.length == 1 && personOf(parts.single) != null) return (personOf(parts.single), '');
    final names = [
      for (final x in parts)
        if (personOf(x) case final id?) archive.byId[id]!.name
        else if (fresh.contains(x) || x.length <= 8 && all.contains(_bare(x))) x // 这一天的新人物，或原文里的称呼（我爸、领导）
    ];
    return names.length == parts.length ? (null, names.join('、')) : (null, pronounUnsure);
  }

  final refs = <int, String>{}, notes = <int, String>{};
  for (final r in [had, raw]) {
    if (r is! Map) continue;
    for (final w in r['who'] is List ? r['who'] as List : const []) {
      if (w is Map && w['n'] is int && w['ref'] is String && (w['ref'] as String).trim().isNotEmpty) refs[w['n'] as int] = (w['ref'] as String).trim();
    }
    for (final t in r['talk'] is List ? r['talk'] as List : const []) {
      if (t is! Map || t['from'] is! int || t['to'] is! int || t['about'] is! String) continue;
      for (var n = t['from'] as int; n <= (t['to'] as int) && n <= input.spots.length; n++) {
        notes[n] = withoutRefs((t['about'] as String).trim());
      }
    }
  }
  for (final (i, spot) in input.spots.indexed) {
    final (id, name) = refs.containsKey(i + 1) ? who(refs[i + 1]!) : (null, pronounUnsure);
    pronouns[spot.card.id]!.add((at: spot.at, written: spot.card.text[spot.at], personId: id, name: name, note: notes[i + 1] ?? ''));
  }
  final seen = <String>{};
  for (final h in [for (final r in [had, raw]) if (r is Map && r['profile'] is List) ...r['profile'] as List]) {
    if (h is! Map) continue;
    final name = h['name'] is String ? (h['name'] as String).trim() : '', quote = h['quote'] is String ? (h['quote'] as String).replaceAll(RegExp(r'<\d+>'), '').trim() : '';
    final value = h['value'] is String ? (h['value'] as String).trim() : '', field = h['field'];
    final c = quote.isEmpty ? null : input.cards.where((c) => _bare(c.text).contains(_bare(quote))).firstOrNull;
    if (c == null) continue;
    // 写法：这张卡里认出的写法；写的是档案里那个人的名字时换成 TA 在这张卡里的写法
    var surface = c.surfaces.containsKey(name) ? name : null;
    if (surface == null) {
      final id = personOf(name);
      surface = [for (final MapEntry(:key, :value) in c.surfaces.entries) if (value != null && value == id) key].firstOrNull;
    }
    if (surface == null) continue;
    final known = c.surfaces[surface] == null ? null : archive.byId[c.surfaces[surface]];
    final v = switch (field) {
      'gender' when (known?.gender ?? '').isEmpty && _titled.hasMatch(quote) => _genders[value], // 已经有的不再建议
      'to_me' when (known?.toMe ?? const []).isEmpty && value.isNotEmpty && value.length <= 12 && _bare(quote).contains(_bare(value)) => value,
      _ => null,
    };
    if (v != null && seen.add('${c.id}|$surface|$field')) profile[c.id]!.add((surface: surface, field: field as String, value: v, quote: quote));
  }
  return (pronouns: pronouns, profile: profile, structural: const [], missing: [for (var n = 1; n <= input.spots.length; n++) if (!refs.containsKey(n)) n]);
}
