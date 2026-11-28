// 全天整理的小句切分（docs/m3-day-summary-plan §3.1）：在中文句读与换行之后切，连续的标点算一处，标点留在前一句；
// 半角 . 和 : 不切（"8.30""3.5 公里"保持完整）。与 lab/day-summary-exp/run_day.py 的 clauses() 同规则。
const _stops = '，。！？；…\n';

/// 返回每个小句在原文里的 [start, end)；只有空白的片段丢掉。
List<(int, int)> splitClauses(String text) {
  final out = <(int, int)>[];
  var start = 0;
  void emit(int end) {
    if (text.substring(start, end).trim().isNotEmpty) out.add((start, end));
    start = end;
  }

  for (var i = 0; i < text.length; i++) {
    if (_stops.contains(text[i]) && (i + 1 == text.length || !_stops.contains(text[i + 1]))) emit(i + 1);
  }
  if (start < text.length) emit(text.length);
  return out;
}
