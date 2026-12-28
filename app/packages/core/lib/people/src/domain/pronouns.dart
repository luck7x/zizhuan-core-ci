// "他 / 她"指谁（docs/person-views-plan.md §3；0.12 改成编号，docs/understand-once-plan.md ①）的纯函数：代码认哪些字是指人的代词、
// 给每一处放上编号让模型逐个填、给下游的原文加标注。实验 lab/understand-exp 用同一条规则（world.py 的 PRONOUN）。
//
// 认"他""她"和"他们""他俩"：不算"其他""吉他""他乡""关心他人"（"他人很好"算），也不算口头禅"他妈"（"他妈妈"算）。
final pronounPattern = RegExp(r'(?<![其吉])(他|她)(们|俩)?(?!人(?!其实|挺|很|真|还|不|特别|好|呢|也|在|都|是)|乡|妈(?!妈))');

/// 原文里每一处代词的位置（UTF-16）。
List<int> pronounOffsets(String text) => [for (final m in pronounPattern.allMatches(text)) m.start];

/// "他们""他俩"。
bool isPlural(String text, int at) => at + 1 < text.length && (text[at + 1] == '们' || text[at + 1] == '俩');

/// 指的不是认识的人（AI、机器、博主、泛指）；认不清。存在 card_pronouns.name 里，读出来换成给模型看的说法。
const pronounNobody = '', pronounUnsure = '?';

/// 每一处后面放上编号 <1>、<2>……，从 [from] 接着数。
({String text, List<int> at}) numberPronouns(String text, int from) {
  final at = pronounOffsets(text);
  return (text: _after(text, {for (final (i, a) in at.indexed) a: '<${from + i}>'}), at: at);
}

/// 给原文加指代标注：在代词后面插"〔名字〕"（[names]：代词位置 → 名字）。给模型看的原文都这样标，模型照抄片段时用 [stripPronounNotes] 去掉。
String annotatePronouns(String text, Map<int, String> names) => _after(text, {for (final MapEntry(:key, :value) in names.entries) key: '〔$value〕'});

String _after(String text, Map<int, String> marks) {
  if (marks.isEmpty) return text;
  final b = StringBuffer();
  var last = 0;
  for (final at in marks.keys.toList()..sort()) {
    if (at < last || at >= text.length) continue;
    final end = at + (isPlural(text, at) ? 2 : 1);
    b
      ..write(text.substring(last, end))
      ..write(marks[at]);
    last = end;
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

/// 以 [at] 这个代词结尾的一小段原文（"他""她"看成一样）：用户答过的"这里是谁"靠它认回同一处，前后改了别的字也还在。
String pronounContext(String text, int at) => text.substring(at < 12 ? 0 : at - 12, at + 1).replaceAll('她', '他');
