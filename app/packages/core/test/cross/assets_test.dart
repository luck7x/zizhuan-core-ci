import 'dart:convert';
import 'dart:io';

import 'package:test/test.dart';
import 'package:crypto/crypto.dart';
import 'package:zizhuan_core/legacy/extraction/src/ai/extract_v3_assets.dart';
import 'package:zizhuan_core/infra/src/ai/model_config.dart';
import 'package:zizhuan_core/legacy/extraction/src/ai/model_extractor.dart' show extractionConfigHash;

void main() {
  test('随包的提示词与 schema 和合同测试用的逐字一致（改了来源要重新运行 tools/gen_extract_assets.py）', () {
    expect(extractV3Prompt, File('../../../lab/model-contract/extract_v3.prompt.md').readAsStringSync());
    expect(extractV3Schema, jsonDecode(File('../../../lab/model-contract/extract_v3.schema.json').readAsStringSync()));
  });
  test('抽取配置哈希包含提示词版本，地址尾斜杠仍规范化，不自动改变旧分析轮次', () {
    const config = ModelConfig(baseUrl: 'https://example.test/v1/', format: ApiFormat.chat, model: 'contract-model');
    final expected = sha256.convert(utf8.encode(jsonEncode(['https://example.test/v1', 'chat', 'contract-model', extractV3PromptVersion]))).toString();
    final old = sha256.convert(utf8.encode(jsonEncode(['https://example.test/v1', 'chat', 'contract-model']))).toString();
    expect(extractionConfigHash(config), expected);
    expect(extractionConfigHash(config), isNot(old));
  });
  test('V1 人名必须完整照抄且不同原文写法分别保留，版本使旧配置失效', () {
    expect(extractV3PromptVersion, 'extract_v3_v1_names');
    for (final rule in [
      '逐字完整照抄', '不得删姓、不得截短或改写名字',
      '"中介小刘"→"小刘"', '"导师陈老师"→"陈老师"',
      '"我表姐小雅"→"小雅"', '"林晓萌"→"林晓萌"',
      '"欧阳老师"→"欧阳老师"', '每种写法各写一条 people',
      '各有独立 ref', '不要合并，也不要自行补全或截短',
    ]) {
      expect(extractV3Prompt, contains(rule));
    }
    expect(extractV3Prompt, isNot(contains('最短名字写法')));
    final old = sha256.convert(utf8.encode(jsonEncode([
      ModelConfig.defaults.baseUrl.replaceAll(RegExp(r'/+$'), ''),
      ModelConfig.defaults.format.name,
      ModelConfig.defaults.model,
      'extract_v3_u1_time2',
    ]))).toString();
    expect(extractionConfigHash(ModelConfig.defaults), isNot(old));
  });
}
