// 文本位置（02 §4.2）：UTF-16 [start,end)，边界不落在字素簇中间（一个表情、带声调的字母、\r\n 都是一个整体）。
import 'package:characters/characters.dart';

/// [text] 里所有合法边界（含 0 和 text.length）。
Set<int> graphemeBoundaries(String text) {
  final out = {0};
  var pos = 0;
  for (final g in text.characters) {
    out.add(pos += g.length);
  }
  return out;
}

/// 模型切出的各段在原文里的位置。段为空、拼不回原文、或切在字素簇中间 → null（整卡致命错误，06 §8.2）。
List<(int, int)>? locateSegments(String text, List<String> segments) {
  if (segments.isEmpty || segments.any((s) => s.isEmpty) || segments.join() != text) return null;
  final ok = graphemeBoundaries(text), spans = <(int, int)>[];
  var pos = 0;
  for (final s in segments) {
    spans.add((pos, pos += s.length));
    if (!ok.contains(pos)) return null;
  }
  return spans;
}

/// [needle] 在 [hay] 里第 [n] 次（从 1 起）出现的位置；只数两端都在字素簇边界上的出现
/// （"e" 不会命中 "é" 的前半个，"👨" 不会命中 "👨‍👩‍👧" 的一部分）。找不到 → null。
(int, int)? locateNth(String hay, String needle, int n) {
  if (needle.isEmpty || n < 1) return null;
  final ok = graphemeBoundaries(hay);
  var from = 0;
  while (true) {
    final i = hay.indexOf(needle, from);
    if (i < 0) return null;
    if (ok.contains(i) && ok.contains(i + needle.length) && --n == 0) return (i, i + needle.length);
    from = i + 1;
  }
}
