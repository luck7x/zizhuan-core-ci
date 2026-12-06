import '../../../base/src/clauses.dart';

/// 提到这个人的小句，按原顺序连起来；没有位置（人工补的人）返回 null。[spans]：称呼在正文里的位置 [[起,止],…]。
String? personClauses(String content, List<List<dynamic>> spans) {
  final text = [
    for (final (start, end) in splitClauses(content))
      if (spans.any((a) => (a[0] as int) < end && start < (a[1] as int))) content.substring(start, end),
  ].join();
  return text.isEmpty ? null : text;
}
