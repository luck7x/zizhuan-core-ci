// "他 / 她"指谁（docs/person-views-plan.md §3）的纯函数：代码认哪些字是单数代词、模型给的片段对到哪一处、给下游的原文加标注。
// 实验 lab/pronoun-exp 用同一个规则计分。
//
// 认的是单数的"他""她"：不算"其他""吉他""他们""她们""他人""他乡""他俩"，也不算口头禅"他妈"（"他妈妈"算）。
final pronounPattern = RegExp(r'(?<![其吉])(他|她)(?!们|人|乡|俩|妈(?!妈))');

/// 原文里每个单数代词的位置（UTF-16）。
List<int> pronounOffsets(String text) => [for (final m in pronounPattern.allMatches(text)) m.start];

/// 模型给的条目（quote 以代词结尾，按原文顺序）→ 代词位置 → 条目。按顺序往后找，找不到再从头找；结尾不是代词、对不上代词位置、
/// 同一处给了两次的都丢掉。
Map<int, Map> locatePronouns(String text, List<Map> items) {
  final occ = pronounOffsets(text).toSet(), out = <int, Map>{};
  var cursor = 0;
  for (final it in items) {
    final q = it['quote'] is String ? (it['quote'] as String).trim() : '';
    if (q.isEmpty || !(q.endsWith('他') || q.endsWith('她'))) continue;
    var i = text.indexOf(q, cursor);
    if (i < 0) i = text.indexOf(q);
    if (i < 0) continue;
    final at = i + q.length - 1;
    if (!occ.contains(at) || out.containsKey(at)) continue;
    out[at] = it;
    cursor = at + 1;
  }
  return out;
}

/// 给原文加指代标注：在代词后面插"〔名字〕"（[names]：代词位置 → 名字）。给模型看的原文都这样标，模型照抄片段时用 [stripPronounNotes] 去掉。
String annotatePronouns(String text, Map<int, String> names) {
  if (names.isEmpty) return text;
  final b = StringBuffer();
  var last = 0;
  for (final at in names.keys.toList()..sort()) {
    if (at < last || at >= text.length) continue;
    b
      ..write(text.substring(last, at + 1))
      ..write('〔${names[at]}〕');
    last = at + 1;
  }
  b.write(text.substring(last));
  return b.toString();
}

final _note = RegExp(r'〔[^〔〕]*〕');

/// 去掉指代标注（核对模型照抄的原文片段时用）。
String stripPronounNotes(String s) => s.replaceAll(_note, '');

/// 写的字和那个人的性别对不上（资料里性别填的是"男 / 女"）：多半是语音输入写错了。性别没填返回 false。
bool pronounMismatch(String written, String gender) {
  final g = gender.trim();
  if (g == '男') return written == '她';
  if (g == '女') return written == '他';
  return false;
}
