// 两个写法听起来一不一样（docs/autobiography-plan.md §7.1 A3）：语音输入分不清的音当成一样。纯函数。
import 'package:lpinyin/lpinyin.dart';

import 'identity.dart';

/// 每个字的读音（多音字有几个），去掉声调，平翘舌、n/l、前后鼻音归到一起；不是汉字的原样小写。
List<Set<String>> _sounds(String text) => [
      for (final c in normalizePersonText(text).runes.map(String.fromCharCode))
        {
          for (final p in PinyinHelper.convertToPinyinArray(c, PinyinFormat.WITHOUT_TONE).followedBy([if (!PinyinHelper.pinyinMap.containsKey(c)) c.toLowerCase()]))
            p.replaceFirst(RegExp(r'^([zcs])h'), p[0]).replaceFirst(RegExp(r'^n'), 'l').replaceFirst(RegExp(r'ng$'), 'n'),
        },
    ];

/// 字数一样、每个字读音都一样、写法不同。一个字的不算（太容易碰上）。
bool soundsSame(String a, String b) {
  if (normalizePersonText(a) == normalizePersonText(b)) return false;
  final x = _sounds(a), y = _sounds(b);
  return x.length >= 2 && x.length == y.length && [for (var i = 0; i < x.length; i++) i].every((i) => x[i].intersection(y[i]).isNotEmpty);
}

/// [form] 像是把 [name] 听错写成的，不是外号或简称：读音一样；或者少了字，但剩下的每个字按顺序都对得上名字里的音
/// （两个字连读成一个也算："玉莹"听成"云"），而且用了名字里没有的字。
bool misheardOf(String form, String name) {
  if (soundsSame(form, name)) return true;
  final chars = name.runes.toSet();
  if (form.runes.length < 2 || form.runes.length >= name.runes.length || form.runes.every(chars.contains)) return false;
  final x = _sounds(form), y = _sounds(name);
  var at = 0;
  for (final s in x) {
    while (at < y.length && s.intersection(y[at]).isEmpty && !(at + 1 < y.length && _fused(s, y[at], y[at + 1]))) {
      at++;
    }
    if (at >= y.length) return false;
    at += s.intersection(y[at]).isEmpty ? 2 : 1;
  }
  return true;
}

/// 两个字连读：头一个字开头的音 + 后一个字收尾的音。
bool _fused(Set<String> one, Set<String> a, Set<String> b) => one.any((s) => a.any((p) => b.any((q) => s[0] == p[0] && s[s.length - 1] == q[q.length - 1])));
