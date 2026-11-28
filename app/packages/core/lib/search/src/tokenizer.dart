import 'package:unorm_dart/unorm_dart.dart' as unorm;

/// 只用于检索，不改变人物的精确匹配 / 别名规范化规则。
String normalizeSearchText(String text) => unorm.nfkc(text).toLowerCase();

final _han = RegExp(
  r'^[\u3400-\u4dbf\u4e00-\u9fff\u{20000}-\u{323af}]+$',
  unicode: true,
);
final _runs = RegExp(
  r'[\u3400-\u4dbf\u4e00-\u9fff\u{20000}-\u{323af}]+|[a-z0-9\u00c0-\u024f\u1e00-\u1eff]+',
  unicode: true,
);

/// 汉字连续段切成重叠二字组，单字保留；拉丁字母 / 数字按词。
/// 保留重复词，供 FTS5 计算词频；查询端另行去重。
List<String> searchTokens(String text) {
  final tokens = <String>[];
  for (final match in _runs.allMatches(normalizeSearchText(text))) {
    final word = match[0]!;
    if (!_han.hasMatch(word)) {
      tokens.add(word);
      continue;
    }
    final chars = word.runes.map(String.fromCharCode).toList();
    if (chars.length == 1) {
      tokens.add(word);
    } else {
      for (var i = 0; i + 1 < chars.length; i++) {
        tokens.add('${chars[i]}${chars[i + 1]}');
      }
    }
  }
  return tokens;
}
