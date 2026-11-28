import 'package:characters/characters.dart';

import '../../../../search/src/tokenizer.dart';

// 高频日记叙述词仅用于候选召回，不作“同一事项”的证据。
const _stop = {
  '今天',
  '昨天',
  '最近',
  '开始',
  '准备',
  '完成',
  '继续',
  '一个',
  '一下',
  '进行',
  '计划',
  '正在',
  '已经',
  '这次',
  '我的',
  '我们',
};
Set<String> matterKeywords(String text) =>
    searchTokens(text).where((t) => !_stop.contains(t)).toSet();
double keywordSimilarity(Set<String> a, Set<String> b) {
  final union = a.union(b).length;
  return union == 0 ? 0 : a.intersection(b).length / union;
}

String eventText({
  String? summary,
  required String content,
  int? spanStart,
  int? spanEnd,
}) {
  if (summary != null && summary.trim().isNotEmpty) return summary;
  final segment =
      spanStart != null &&
          spanEnd != null &&
          spanStart >= 0 &&
          spanEnd > spanStart &&
          spanEnd <= content.length
      ? content.substring(spanStart, spanEnd)
      : content;
  return segment.characters.take(200).join();
}
