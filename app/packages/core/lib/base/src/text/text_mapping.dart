// 跨 revision 的文本映射（06 §2.4）：编辑后把旧位置、旧锚点搬到新正文上。
import 'package:diff_match_patch/diff_match_patch.dart';

class TextAnchor {
  const TextAnchor(this.start, this.end, this.text, this.before, this.after);

  /// 从正文的 [start,end) 取锚点，前后各带 8 个字作上下文。
  factory TextAnchor.at(String content, int start, int end) => TextAnchor(start, end, content.substring(start, end),
      content.substring(start < 8 ? 0 : start - 8, start), content.substring(end, end + 8 > content.length ? content.length : end + 8));
  final int start, end;
  final String text, before, after;
}

class TextMapping {
  TextMapping(this.oldText, this.newText) : _diffs = DiffMatchPatch().diff(oldText, newText);
  TextMapping._(this.oldText, this.newText, this._diffs);

  /// 已经知道换了哪几处（[edits] 按位置排、不重叠），不用猜差异：位置搬得一字不差。每处前面都留一段"不变"（可以是空的），紧挨着的两处才分得开。
  factory TextMapping.replacing(String oldText, List<({int start, int end, String text})> edits) {
    final diffs = <Diff>[];
    var last = 0;
    for (final e in edits) {
      diffs.addAll([Diff(DIFF_EQUAL, oldText.substring(last, e.start)), Diff(DIFF_DELETE, oldText.substring(e.start, e.end)), Diff(DIFF_INSERT, e.text)]);
      last = e.end;
    }
    diffs.add(Diff(DIFF_EQUAL, oldText.substring(last)));
    return TextMapping._(oldText, [for (final d in diffs) if (d.operation != DIFF_DELETE) d.text].join(), diffs);
  }
  final String oldText, newText;
  final List<Diff> _diffs;
  final _dmp = DiffMatchPatch();

  /// 旧正文里"第 p 个字的起点" → 新位置。p 落在被删掉的文字里 → 删除点；p 前面紧挨着新插入的文字 → 排在插入之后。
  int map(int p) {
    var oldPos = 0, newPos = 0;
    for (var i = 0; i < _diffs.length; i++) {
      final d = _diffs[i], n = d.text.length;
      if (d.operation == DIFF_INSERT) {
        newPos += n;
      } else {
        if (p < oldPos + n) {
          if (d.operation == DIFF_EQUAL) return newPos + (p - oldPos);
          // 落在被删的文字里。diff 若把"替换"写成 先插入、后删除，插入的文字已经排在前面了：把它算回区间里
          final prev = i > 0 ? _diffs[i - 1] : null;
          return prev != null && prev.operation == DIFF_INSERT && p == oldPos ? newPos - prev.text.length : newPos;
        }
        oldPos += n;
        if (d.operation == DIFF_EQUAL) newPos += n;
      }
    }
    return newPos;
  }

  /// 区间的右端（不含）→ 新位置。与 [map] 的区别：
  /// - 右端落在不变的文字后面、其后紧挨着新插入的文字 → 不把插入算进来（那是加在区间后面的）；
  /// - 右端落在被删掉的文字里（区间的尾部被删）且删除后面紧跟着插入 → 这是"替换"，把替换进来的文字算进区间；
  ///   没有紧跟的插入 → 删除点（整段被纯删除时区间为空）。
  int _mapEnd(int p) {
    var oldPos = 0, newPos = 0;
    if (p == 0) return 0;
    for (var i = 0; i < _diffs.length; i++) {
      final d = _diffs[i], n = d.text.length;
      if (d.operation == DIFF_INSERT) {
        newPos += n;
      } else {
        if (p <= oldPos + n) {
          if (d.operation == DIFF_EQUAL) return newPos + (p - oldPos);
          final next = i + 1 < _diffs.length ? _diffs[i + 1] : null;
          return next != null && next.operation == DIFF_INSERT ? newPos + next.text.length : newPos;
        }
        oldPos += n;
        if (d.operation == DIFF_EQUAL) newPos += n;
      }
    }
    return newPos;
  }

  /// 区间按位置搬过去（文字可以变）。整段被删光 → null。事件身份的锚点用这个：身份跟着位置走，文字变没变由匹配规则处理。
  (int, int)? mapRange(int start, int end) {
    final s = map(start), e = _mapEnd(end);
    return s < e ? (s, e) : null;
  }

  /// 锚点按位置搬过去，文字可以变（AI 校对改掉的就是锚点里的名字）。整段被删光 → null。
  TextAnchor? moved(TextAnchor a) {
    final r = mapRange(a.start, a.end);
    return r == null ? null : TextAnchor.at(newText, r.$1, r.$2);
  }

  /// 覆盖锚点的重映射：文字必须还在。按顺序尝试：
  /// ① 按位置搬过去后文字相同；② 新正文里唯一找到 前文+文字+后文；③ 唯一找到文字，且它在新正文里的前后文与原来的相似度 ≥ 0.6（算法见 [_contextSimilarity]）。
  /// 都不成立 → null（needs_review）。
  TextAnchor? remap(TextAnchor a) {
    final r = mapRange(a.start, a.end);
    if (r != null && newText.substring(r.$1, r.$2) == a.text) return TextAnchor.at(newText, r.$1, r.$2);
    final full = '${a.before}${a.text}${a.after}';
    final i = _uniqueIndex(full);
    if (i != null) return TextAnchor.at(newText, i + a.before.length, i + a.before.length + a.text.length);
    final j = _uniqueIndex(a.text);
    if (j != null) {
      final c = TextAnchor.at(newText, j, j + a.text.length);
      if (_contextSimilarity(a, c) >= .6) return c;
    }
    return null;
  }

  int? _uniqueIndex(String needle) {
    if (needle.isEmpty) return null;
    final i = newText.indexOf(needle);
    return i >= 0 && newText.indexOf(needle, i + 1) < 0 ? i : null;
  }

  /// 前后文相似度：前文各取紧挨锚点的等长一段、后文同理（正文开头结尾处上下文会短一些，所以先裁成等长），
  /// 1 − 两段编辑距离之和 / 两段长度之和。前后都没有上下文可比 → 0（只凭文字唯一不够）。
  double _contextSimilarity(TextAnchor x, TextAnchor y) {
    final b = x.before.length < y.before.length ? x.before.length : y.before.length;
    final f = x.after.length < y.after.length ? x.after.length : y.after.length;
    if (b + f == 0) return 0;
    int lev(String p, String q) => _dmp.diff_levenshtein(_dmp.diff(p, q));
    final d = lev(x.before.substring(x.before.length - b), y.before.substring(y.before.length - b)) + lev(x.after.substring(0, f), y.after.substring(0, f));
    return 1 - d / (b + f);
  }
}
