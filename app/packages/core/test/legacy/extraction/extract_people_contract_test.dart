// 合同中的人物均为虚构；离线不请求，密钥沿用现有测试环境变量。
import 'dart:convert';
import 'dart:io';

import 'package:test/test.dart';
import 'package:zizhuan_core/infra/src/ai/clients.dart';
import 'package:zizhuan_core/legacy/extraction/src/ai/extract_v3_assets.dart';
import 'package:zizhuan_core/infra/src/ai/model_config.dart';
import 'package:zizhuan_core/legacy/extraction/src/ai/model_extractor.dart';
import 'package:zizhuan_core/legacy/extraction/src/pipeline/validate.dart';

const _cases = [
  (
    id: '全名不删姓',
    text: '昨天手指划伤了，林晓萌陪着去诊所包扎照顾。',
    surfaces: ['林晓萌'],
    descriptors: <String, String>{},
  ),
  (
    id: '只去身份前缀',
    text: '和中介小刘看了两套房。',
    surfaces: ['小刘'],
    descriptors: {'小刘': '中介'},
  ),
  (
    id: '导师加称谓',
    text: '导师陈老师让我周五交初稿。',
    surfaces: ['陈老师'],
    descriptors: <String, String>{},
  ),
  (
    id: '复姓加称谓',
    text: '欧阳老师下午来实验室看了一眼。',
    surfaces: ['欧阳老师'],
    descriptors: <String, String>{},
  ),
  (
    id: '全名与简称分别保留',
    text: '林晓萌来了。晓萌说她下周回家。',
    surfaces: ['林晓萌', '晓萌'],
    descriptors: <String, String>{},
  ),
];

void main() {
  final key = Platform.environment['MODEL_SERVICE_API_KEY'];
  for (final sample in _cases) {
    for (var attempt = 1; attempt <= 2; attempt++) {
      test(
        'V1 真实人名合同 ${sample.id} 第$attempt次',
        () async {
          final http = ModelHttp();
          addTearDown(http.close);
          final extractor = ModelExtractor(
            http,
            ModelConfig.defaults,
            key: key!,
          );
          final reply = await extractor.extract(
            sample.text,
            '2026-11-19T20:00:00+08:00',
          );
          expect(reply.error, isNull, reason: '服务错误不能算合同通过');
          final raw = reply.raw as Map;
          final people = (raw['people'] as List).cast<Map>();
          print('[V1 actual] ${sample.id} #$attempt: ${jsonEncode([
            for (final p in people)
              {'surface': p['surface'], 'descriptor': p['descriptor']},
          ])}');
          expect(
            people.map((p) => p['surface']),
            unorderedEquals(sample.surfaces),
            reason: '完整保留原文名字；多个写法不可合并，也不可删姓或补全',
          );
          expect(people.map((p) => p['ref']).toSet(), hasLength(people.length));
          for (final p in people) {
            expect(sample.text, contains(p['surface'] as String));
            if (sample.descriptors[p['surface']] case final String expected) {
              expect(p['descriptor'], expected);
            }
          }
          final prepared = prepareExtraction(sample.text, raw, extractV3Schema);
          expect(prepared.fatal, isEmpty);
          expect(prepared.dropped, isEmpty);
        },
        skip: key == null || key.trim().isEmpty
            ? '未设置 MODEL_SERVICE_API_KEY，离线不请求模型'
            : false,
        timeout: const Timeout(Duration(minutes: 5)),
      );
    }
  }
}
