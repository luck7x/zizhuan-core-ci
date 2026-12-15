// 认人的输入（docs/people-plan.md §3、§4，S1）：一张卡上 AI 观察到的人，与来源格式无关。
// 现在由 legacy 从逐卡抽取的输出转换（extract_v3）；第 5 步换成专用来源。过滤（代词、空称呼、找不到位置）在认人里做。

/// 来源里声明的一个人（抽取输出的 people 一项）。事实按 [ref] 求身份。
class PersonRef {
  const PersonRef(this.ref, this.surface, this.descriptor, [this.hint = '']);
  final String ref, surface, descriptor;
  final String hint; // v23：认人时模型判断它指档案里的哪个人（人物 id；空 = 没判断）。别名对不上时用，用户的纠正始终优先
}

/// 一次出现。[origin]：`mention` = 某段的人物提及（带角色与段内位置；位置可能为空，由认人丢弃）；
/// `fact` = 只被大事 / 关系引用（没有角色和位置，不生成提及）。顺序就是来源里的顺序（影响生成行的顺序）。
class PersonOccurrence {
  const PersonOccurrence.mention(this.ref, this.segment, String this.role, this.spans) : origin = 'mention';
  const PersonOccurrence.fact(this.ref, this.segment)
      : origin = 'fact',
        role = null,
        spans = const [];
  final String ref, origin;
  final int segment;
  final String? role;
  final List<(int, int)> spans; // 段内位置（相对段起点，UTF-16，左闭右开）
}

class CardPersonInput {
  const CardPersonInput({required this.segmentTexts, required this.refs, required this.occurrences});
  final List<String> segmentTexts; // 当前有效切段的各段原文
  final List<PersonRef> refs;
  final List<PersonOccurrence> occurrences;
}
