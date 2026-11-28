import 'dart:convert';
import 'dart:io';

import 'package:test/test.dart';
import 'package:zizhuan_core/infra/src/ai/clients.dart';
import 'package:zizhuan_core/infra/src/ai/model_config.dart';
import 'package:zizhuan_core/people/src/ai/person_info_planner.dart';
import 'package:zizhuan_core/people/src/ai/person_info_v1_assets.dart';
import 'package:zizhuan_core/infra/src/ai/json_schema.dart' show schemaErrors;
import 'package:zizhuan_core/demo/demo_data.dart';
import 'package:zizhuan_core/people/src/pipeline/person_info_context.dart';

Map<String, Object?> teacherEvidence() {
  final records = <({int day, String time, Map<String, Object?> evidence})>[];
  for (var i = 0; i < demoCards.length; i++) {
    final card = demoCards[i], extract = card.extraction;
    final refs = {
      for (final p in (extract['people'] as List).cast<Map>())
        if (p['surface'] == '陈老师') p['ref'],
    };
    for (final event in (extract['events'] as List).cast<Map>()) {
      if (!(event['mentions'] as List).cast<Map>().any(
        (m) => refs.contains(m['person']),
      )) {
        continue;
      }
      final person = (extract['people'] as List).cast<Map>().firstWhere(
        (p) => refs.contains(p['ref']),
      );
      records.add((
        day: card.dayOffset,
        time: card.time,
        evidence: {
          'card_id': 'demo-card-$i',
          'text':
              ((extract['segments'] as List)[event['segment'] as int]
                  as Map)['text'],
          'surface': '陈老师',
          'descriptor': person['descriptor'],
        },
      ));
    }
  }
  records.sort(
    (a, b) =>
        a.day != b.day ? b.day.compareTo(a.day) : b.time.compareTo(a.time),
  );
  return {
    'target': '陈老师',
    'fields': <Map<String, String>>[],
    'evidence': records.map((r) => r.evidence).toList(),
  };
}

void main() {
  test('人物资料资产升级为稳定属性版，正式提示词与schema逐字对应，保留原响应协议', () {
    expect(personInfoV1PromptVersion, 'person_info_v1_attributes2');
    expect(
      personInfoV1Prompt,
      File('../../../lab/model-contract/person_info_v1.prompt.md')
          .readAsStringSync(),
    );
    expect(
      personInfoV1Schema,
      jsonDecode(
        File('../../../lab/model-contract/person_info_v1.schema.json')
            .readAsStringSync(),
      ),
    );
    expect(personInfoV1Prompt, contains('相对稳定的属性'));
    expect(personInfoV1Prompt, contains('会议时间 · 下周四'));
    expect(personInfoV1Prompt, contains('小张这周在赶论文'));
    expect(personInfoV1Schema['properties']['suggestions']['maxItems'], 5);
    expect(
      personInfoV1Schema['properties']['suggestions']['items']['required'],
      ['label', 'value', 'card_id', 'quote'],
    );
    expect(
      schemaErrors({
        'suggestions': [
          {'label': '关系', 'value': '导师', 'card_id': 'demo', 'quote': '导师陈老师'},
        ],
      }, personInfoV1Schema),
      isEmpty,
    );
    expect(
      schemaErrors({
        'suggestions': [
          {'label': '关系', 'value': '导师', 'card_id': 'demo'},
        ],
      }, personInfoV1Schema),
      isNotEmpty,
    );
    expect(teacherEvidence()['evidence'] as List, hasLength(5));
  });

  final key = Platform.environment['MODEL_SERVICE_API_KEY'];
  for (var attempt = 1; attempt <= 2; attempt++) {
    test(
      '人物稳定属性真实合同 陈老师五片段 第$attempt次',
      () async {
        final http = ModelHttp();
        addTearDown(http.close);
        final input = teacherEvidence();
        final result = await PersonInfoPlanner.fromConfig(
          http,
          ModelConfig.defaults,
          key: key!,
        ).plan(input, beforeRequest: () async {});
        print(
          '[person_info actual] #$attempt ${jsonEncode({'error': result.error?.name, 'suggestions': result.suggestions})}',
        );
        expect(result.error, isNull);
        expect(
          schemaErrors({'suggestions': result.suggestions}, personInfoV1Schema),
          isEmpty,
        );
        expect(result.suggestions.length, lessThanOrEqualTo(5));
        final ctx = PersonInfoContext('demo-teacher', input, {}, 'contract');
        expect(
          validatedPersonInfoSuggestions(ctx, result.suggestions).length,
          result.suggestions.length,
          reason: '每项必须有来自五条片段的逐字证据',
        );
        expect(result.suggestions.any((s) => s['value'] == '导师'), isTrue);
        for (final suggestion in result.suggestions) {
          expect(
            suggestion['label'] as String,
            isNot(matches(RegExp('会议|时间|日程|安排|计划|状态|进度|评价|心情|情绪|论文'))),
          );
          expect(
            '${suggestion['label']} ${suggestion['value']}',
            isNot(contains('下周四')),
          );
        }
      },
      skip: key == null || key.trim().isEmpty
          ? '未设置 MODEL_SERVICE_API_KEY，离线不请求模型'
          : false,
      timeout: const Timeout(Duration(minutes: 3)),
    );
  }
}
