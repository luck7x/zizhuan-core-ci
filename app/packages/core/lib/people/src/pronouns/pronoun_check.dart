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

const _sides = '，。！？；：、“”（）()\n';

/// 同一小句里两个人对着做一件事（"林晓师姐问他""他为什么坐林晓旁边"），代词就不可能还是写了名字的那个人。[names]：TA 的名字和别名。
/// 后面跟着"的""自己""妈"的（"林晓给他妈打电话"）是在说 TA 自己的，不算。真实卡片 263 处里查出 7 处，全是认错的（2026-12-29）。
bool pronounClash(String text, int at, Iterable<String> names) {
  final who = [for (final n in names) if (n.length >= 2) RegExp.escape(n)].join('|');
  if (who.isEmpty) return false;
  var from = at, to = at + 1;
  while (from > 0 && !_sides.contains(text[from - 1])) {
    from--;
  }
  while (to < text.length && !_sides.contains(text[to])) {
    to++;
  }
  final before = text.substring(from, at), after = text.substring(at + 1, to);
  return !_own.hasMatch(after) && RegExp('(?:$who)(?:师兄|师姐|师弟|师妹|老师|学长|学姐|哥|姐)?[^我你他她们人的]{0,5}[问找叫喊约追打亲抱骂教陪送跟和对给帮]\$').hasMatch(before) ||
      RegExp('^[^我你他她们的]{0,8}(?:[坐跟和找问追教陪给对帮]|知道|觉得|认为|以为|笃定|相信|希望|猜)(?:$who)').hasMatch(after) ||
      before.endsWith('不是') && RegExp('^[^，]{0,4}，是(?:$who)').hasMatch(text.substring(at + 1));
}

/// 同一张卡里说某个人时几乎都写一个字，写成另一个字的那几处（编号）：多半是语音转错，也可能说的本来就是另一个人。
/// 换成 TA 以后这个线索没了：真实卡片里梦见打了那个男的，每一遍都认成了对象（2026-12-29）。只要零星冒出来的：连着一串都写那个字，是那一段语音都转错了。
List<int> oddSpots(PronounInput input, Map<String, List<PronounRef>> pronouns) {
  final out = <int>[];
  var base = 0;
  for (final c in input.cards) {
    final refs = pronouns[c.id]!, by = <String, List<int>>{};
    for (final (i, r) in refs.indexed) {
      if (r.personId case final id?) (by[id] ??= []).add(i);
    }
    for (final at in by.values) {
      final she = [for (final i in at) if (refs[i].written == '她') i], he = [for (final i in at) if (refs[i].written == '他') i];
      final (few, many) = she.length < he.length ? (she, he) : (he, she);
      if (many.length < 5 || many.length < few.length * 2) continue;
      for (final i in few) {
        var from = i, to = i;
        while (from > 0 && refs[from - 1].written == refs[i].written) {
          from--;
        }
        while (to + 1 < refs.length && refs[to + 1].written == refs[i].written) {
          to++;
        }
        if (few.where((x) => x >= from && x <= to).length <= 2) out.add(base + i + 1);
      }
    }
    base += refs.length;
  }
  return out..sort();
}

/// "他们""他俩"只写了一个人（"陈可他们"写陈可的不算）。[one]：那个人的名字和别名。
bool _onlyOne(String text, int at, Iterable<String> one) =>
    RegExp('^[们俩]').hasMatch(text.substring(at + 1)) && !one.any((n) => n.isNotEmpty && text.substring(0, at).endsWith(n));

/// 按现在的规矩，这一天认好的（[pronouns]，存着的那份）有没有该再看的：突然换了字的、"他们"只写了一个人的。升级时挑日子用。
bool needsSecondLook(PronounInput input, Map<String, List<PronounRef>> pronouns) =>
    oddSpots(input, pronouns).isNotEmpty ||
    input.cards.any((c) => pronouns[c.id]!.any((r) => switch (input.archive.byId[r.personId]) { final p? => _onlyOne(c.text, r.at, [p.name, ...p.aliases]), _ => false }));

/// 照原来的字又认了一遍（[second]）：[odd] 这几处认出了别人，而且性别和写的字对得上，才换过来；别的都用第一遍的。
Map<String, Object?> takeSecond(Map<Object?, Object?> first, Object? second, List<int> odd, PronounInput input) {
  final a = checkDayPronouns(first, input), b = checkDayPronouns(second, input);
  final before = [for (final c in input.cards) ...a.pronouns[c.id]!], after = [for (final c in input.cards) ...b.pronouns[c.id]!];
  bool fits(PronounRef r) {
    final gender = r.personId != null ? input.archive.byId[r.personId]!.gender : r.name.contains('女') ? '女' : r.name.contains('男') ? '男' : '';
    return gender != (r.written == '他' ? '女' : '男');
  }

  final swap = {
    for (final n in odd)
      if (b.structural.isEmpty && !b.clash.containsKey(n))
        if (after[n - 1] case final r when r.name != pronounUnsure && (r.personId != null || r.name.isNotEmpty) && !r.name.contains('、') && r.personId != before[n - 1].personId && fits(r)) n,
  };
  if (swap.isEmpty) return first.cast();
  Object? ref(int n) => ((second as Map)['who'] as List).lastWhere((w) => w is Map && w['n'] == n);
  return {...first.cast<String, Object?>(), 'who': [for (final w in first['who'] as List) if (w is! Map || !swap.contains(w['n'])) w, for (final n in swap) ref(n)]};
}

final _own = RegExp('^(?:的(?!时候)|自己|家|爸|妈|哥|姐|弟|妹|爷|奶|外婆|外公|对象|女朋友|男朋友|前男友|前女友|前对象|老公|老婆|室友|导师|老师|领导|同学|朋友|们)');

/// [missing]：没填的编号（补问用）。[clash]：填了，但和同一句里写着的名字自相矛盾的编号 → 填的是谁。[single]："他们""他俩"只写了一个人的。[had]：上一次已经填好的，和这次的合在一起。
({Map<String, List<PronounRef>> pronouns, Map<String, List<ProfileHint>> profile, List<String> structural, List<int> missing, Map<int, String> clash, Map<int, String> single}) checkDayPronouns(
    Object? raw, PronounInput input, {Object? had}) {
  final pronouns = <String, List<PronounRef>>{for (final c in input.cards) c.id: []}, profile = <String, List<ProfileHint>>{for (final c in input.cards) c.id: []};
  if (raw is! Map || raw['who'] is! List) {
    return (pronouns: pronouns, profile: profile, structural: const ['顶层应是 {"talk": [...], "who": [{"n": 1, "ref": "P1"}, ...], "profile": [...]}'], missing: const [], clash: const {}, single: const {});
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
  final clash = <int, String>{}, single = <int, String>{};
  for (final (i, spot) in input.spots.indexed) {
    var (id, name) = refs.containsKey(i + 1) ? who(refs[i + 1]!) : (null, pronounUnsure);
    final twice = name.split('、'), one = id == null ? [if (twice.length == 1) name] : [archive.byId[id]!.name, ...archive.byId[id]!.aliases];
    if (twice.toSet().length < twice.length || pronounClash(spot.card.text, spot.at, one)) {
      clash[i + 1] = id == null ? name : archive.byId[id]!.name;
      (id, name) = (null, pronounUnsure); // 再问一次还这样，就是不确定
    }
    // "陈可他们"是陈可那边的人，只写陈可也行；单说"他们""他俩"，至少两个
    if (id != null && _onlyOne(spot.card.text, spot.at, one)) single[i + 1] = archive.byId[id]!.name;
    pronouns[spot.card.id]!.add((at: spot.at, written: spot.card.text[spot.at], personId: id, name: name, note: notes[i + 1] ?? ''));
  }
  final seen = <String>{};
  for (final h in [for (final r in [had, raw]) if (r is Map && r['profile'] is List) ...r['profile'] as List]) {
    if (h is! Map) continue;
    final name = h['name'] is String ? (h['name'] as String).trim() : '', quote = h['quote'] is String ? (h['quote'] as String).replaceAll(RegExp(r'<\d+>'), '').trim() : '';
    final value = h['value'] is String ? (h['value'] as String).trim() : '', field = h['field'];
    // 发出去的原文里"他""她"换成了 TA：照抄来的依据换回原来的字
    final like = RegExp([for (final x in quote.replaceAll(RegExp(r'\s'), '').split('TA')) RegExp.escape(x)].join('[他她]'));
    final c = quote.isEmpty ? null : input.cards.where((c) => like.hasMatch(_bare(c.text))).firstOrNull;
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
    if (v != null && seen.add('${c.id}|$surface|$field')) profile[c.id]!.add((surface: surface, field: field as String, value: v, quote: like.stringMatch(c.text) ?? quote));
  }
  return (pronouns: pronouns, profile: profile, structural: const [], missing: [for (var n = 1; n <= input.spots.length; n++) if (!refs.containsKey(n)) n], clash: clash, single: single);
}
