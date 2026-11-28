import 'package:test/test.dart';
import 'package:zizhuan_core/search/src/tokenizer.dart';

void main() {
  test('连续汉字重叠二字组、独立单字和拉丁数字词使用同一切分', () {
    expect(searchTokens('找实习，学 Guitar42 2026'), [
      '找实',
      '实习',
      '学',
      'guitar42',
      '2026',
    ]);
    expect(searchTokens('实验实验'), ['实验', '验实', '实验']);
    expect(searchTokens('𠀀研习'), ['𠀀研', '研习']);
  });
  test('NFKC 包含全角、兼容字符和组合字符，不是仅 ASCII 宽度替换', () {
    expect(searchTokens('ＡＩ １２３ ① ﬃ Cafe\u0301'), [
      'ai',
      '123',
      '1',
      'ffi',
      'café',
    ]);
    expect(normalizeSearchText('％＿'), '%_');
  });
  test('引号、星号、百分号、下划线不成为 FTS 语法或词', () {
    expect(searchTokens('"找房" OR * % _'), ['找房', 'or']);
    expect(searchTokens('"*%_'), isEmpty);
  });
}
