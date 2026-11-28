import 'dart:math';

import 'package:test/test.dart';
import 'package:zizhuan_core/base/src/text/spans.dart';

// 每个元素是一个完整的字素簇，且任意相邻拼接都不会粘成一个簇
const pieces = [
  '我', '张', '。', '，', '！', 'a', 'e', 'Z', '3', ' ', '\n', '\r\n', '　',
  '😀', '👍🏽', '👨‍👩‍👧', '👨', '🇨🇳', '1️⃣', 'e\u0301', 'a\u0308', '𠮷', '龘', 'ｶﾞ',
];

void main() {
  test('具体例子', () {
    expect(locateSegments('和小张吃饭。😀真开心。', ['和小张吃饭。', '😀真开心。']), [(0, 6), (6, 12)]);
    expect(locateSegments('好😀', ['好\u{D83D}', '\u{DE00}']), isNull, reason: '切在代理对中间');
    expect(locateSegments('cafe\u0301。', ['cafe', '\u0301。']), isNull, reason: '切在字母和组合符之间');
    expect(locateSegments('a\r\nb', ['a\r', '\nb']), isNull, reason: r'\r\n 是一个整体');
    expect(locateSegments('ab', ['a', '', 'b']), isNull);
    expect(locateSegments('ab', ['a', 'c']), isNull);
    expect(locateNth('e\u0301 和 e', 'e', 1), (5, 6), reason: '跳过 é 里的 e');
    expect(locateNth('👨‍👩‍👧和👨', '👨', 1), (9, 11), reason: '跳过家庭表情里的 👨');
    expect(locateNth('周五见，下周五再见', '周五', 2), (5, 7));
    expect(locateNth('周五', '周五', 2), isNull);
    expect(locateNth('周五', '', 1), isNull);
  });

  test('属性：1000 组随机文本（中文、表情、组合字符、换行）', () {
    final rnd = Random(20261115);
    for (var round = 0; round < 1000; round++) {
      final ps = [for (var i = 0, n = 1 + rnd.nextInt(30); i < n; i++) pieces[rnd.nextInt(pieces.length)]];
      final text = ps.join();
      final starts = <int>[0];
      for (final p in ps) {
        starts.add(starts.last + p.length);
      }
      expect(graphemeBoundaries(text), starts.toSet(), reason: 'round $round: ${text.runes.toList()}');

      // 1. 在簇边界上任意切 → 定位成功，各段首尾相接、盖满全文、文字一致
      final cuts = {for (var i = 1; i < ps.length; i++) if (rnd.nextBool()) i}.toList()..sort();
      final segs = <String>[];
      var prev = 0;
      for (final c in [...cuts, ps.length]) {
        segs.add(ps.sublist(prev, c).join());
        prev = c;
      }
      final spans = locateSegments(text, segs)!;
      expect(spans.first.$1, 0);
      expect(spans.last.$2, text.length);
      for (var i = 0; i < spans.length; i++) {
        expect(text.substring(spans[i].$1, spans[i].$2), segs[i]);
        if (i > 0) expect(spans[i].$1, spans[i - 1].$2);
      }

      // 2. 切在任何一个簇的中间 → 拒绝
      for (var i = 0; i < ps.length; i++) {
        for (var k = 1; k < ps[i].length; k++) {
          final at = starts[i] + k;
          expect(locateSegments(text, [text.substring(0, at), text.substring(at)]), isNull, reason: 'round $round cut $at');
        }
      }

      // 3. 第 n 次出现：与"按簇数"的结果一致
      final needle = ps[rnd.nextInt(ps.length)];
      final at = [for (var i = 0; i < ps.length; i++) if (ps[i] == needle) starts[i]];
      for (var n = 1; n <= at.length; n++) {
        expect(locateNth(text, needle, n), (at[n - 1], at[n - 1] + needle.length), reason: 'round $round needle ${needle.runes.toList()} n=$n');
      }
      expect(locateNth(text, needle, at.length + 1), isNull);
    }
  });
}
