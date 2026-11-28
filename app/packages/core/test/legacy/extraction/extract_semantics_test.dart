// 合同只含虚构人物；真实服务沿用 MODEL_SERVICE_API_KEY，离线不发请求。
import 'dart:convert';
import 'dart:io';

import 'package:test/test.dart';
import 'package:timezone/data/latest.dart' as tzdata;
import 'package:zizhuan_core/infra/src/ai/clients.dart';
import 'package:zizhuan_core/legacy/extraction/src/ai/extract_v3_assets.dart';
import 'package:zizhuan_core/infra/src/ai/model_config.dart';
import 'package:zizhuan_core/legacy/extraction/src/ai/model_extractor.dart';
import 'package:zizhuan_core/base/src/text/spans.dart';
import 'package:zizhuan_core/legacy/extraction/src/pipeline/validate.dart';
import 'package:zizhuan_core/legacy/extraction/src/pipeline/time_stage.dart';

const _inputIso = '2026-11-19T20:00:00+08:00';
Map extractionTimes(Map payload) => computeTimes(
  payload,
  inputUtcMs: DateTime.parse(_inputIso).millisecondsSinceEpoch,
  tzName: 'Asia/Shanghai',
  dayBoundaryMin: 240,
);

void verifySemantics(Map sample, Object? raw) {
  final text = sample['text'] as String,
      prepared = prepareExtraction(text, raw, extractV3Schema);
  expect(prepared.fatal, isEmpty, reason: sample['id'] as String);
  expect(prepared.dropped, isEmpty, reason: sample['id'] as String);
  final data = prepared.payload,
      segments = (data['segments'] as List).cast<Map>();
  final clauses = (sample['clauses'] as List).cast<String>();
  expect(segments, hasLength(clauses.length));
  final spans = locateSegments(
    text,
    segments.map((s) => s['text'] as String).toList(),
  );
  expect(spans, isNotNull);
  expect(spans!.first.$1, 0);
  expect(spans.last.$2, text.length);
  final people = (data['people'] as List).cast<Map>();
  expect(
    people.map((p) => p['surface']),
    unorderedEquals(sample['people'] as List),
  );
  final aliases = {for (final p in people) p['ref']: p['surface']};
  final events = (data['events'] as List).cast<Map>().toList()
    ..sort((a, b) => (a['segment'] as int).compareTo(b['segment'] as int));
  expect(events, hasLength(clauses.length));
  for (var i = 0; i < clauses.length; i++) {
    final start = text.indexOf(clauses[i]),
        end = start + clauses[i].length,
        span = spans[i];
    expect(start, greaterThanOrEqualTo(0));
    expect(span.$1, lessThanOrEqualTo(start));
    expect(span.$2, greaterThanOrEqualTo(end));
    if (i > 0) {
      expect(spans[i - 1].$2, span.$1, reason: '段边界连续、无重复原文');
      expect(
        span.$1,
        greaterThanOrEqualTo(
          text.indexOf(clauses[i - 1]) + clauses[i - 1].length,
        ),
      );
    }
    if (i + 1 < clauses.length) {
      expect(
        span.$2,
        lessThanOrEqualTo(text.indexOf(clauses[i + 1])),
        reason: '不能把下一个独立事项混入本段',
      );
    }
    final tense = (sample['tenses'] as List)[i];
    if (tense != null) {
      expect(events[i]['tense'], tense);
    } else {
      // 多人反例未给时间，约束不凭空推成未来计划；其余由 schema 校验。
      expect(events[i]['tense'], isNot('planned'));
    }
    final mentions = (events[i]['mentions'] as List).cast<Map>();
    expect(
      mentions.map((m) => aliases[m['person']]),
      unorderedEquals((sample['mentions'] as List)[i] as List),
    );
    for (final m in mentions) {
      expect(m['role'], 'participant');
    }
    final expectedWhen = (sample['expectedWhen'] as Map?)?['$i'] as Map?;
    if (expectedWhen != null) {
      expect(
        events[i]['time_mentions'] as List,
        contains(
          allOf(
            containsPair('surface', expectedWhen['surface']),
            containsPair('role', 'when'),
            containsPair('target', 'event'),
          ),
        ),
        reason: '起因与就医共用原文的昨天，不得丢弃或改指其它事件',
      );
      final time = ((extractionTimes(data)['events'] as List).cast<Map>())
          .singleWhere((e) => e['segment'] == i);
      expect(time['occurs_status'], 'resolved');
      expect(time['occurs_source'], 'rule');
      expect(time['occurrence_date'], expectedWhen['date']);
    }
  }
}

Map fixture(Map sample) => {
  'segments': [
    for (final text in sample['segments'] as List) {'text': text},
  ],
  'people': [
    for (var i = 0; i < (sample['people'] as List).length; i++)
      {
        'ref': 'p$i',
        'surface': (sample['people'] as List)[i],
        'descriptor': '',
      },
  ],
  'events': [
    for (var i = 0; i < (sample['segments'] as List).length; i++)
      {
        'segment': i,
        'summary': (sample['clauses'] as List)[i],
        'tense': (sample['tenses'] as List)[i] ?? 'ongoing',
        'self_project_hint': 'none',
        'time_mentions': [
          if ((sample['expectedWhen'] as Map?)?['$i'] case final Map expected)
            {
              'surface': expected['surface'],
              'occurrence': 1,
              'role': 'when',
              'target': 'event',
            },
        ],
        'mentions': [
          for (final person in (sample['mentions'] as List)[i] as List)
            {
              'person': 'p${(sample['people'] as List).indexOf(person)}',
              'role': 'participant',
            },
        ],
      },
  ],
  'milestones': [],
  'relations': [],
};

void main() {
  setUpAll(tzdata.initializeTimeZones);
  final samples = (jsonDecode(
    File('test/legacy/extraction/extract_semantics_cases.json').readAsStringSync(),
  ) as List).cast<Map>();
  for (final sample in samples) {
    test(
      'U1 离线语义合同 ${sample['id']}',
      () => verifySemantics(sample, fixture(sample)),
    );
  }
  test('U1 合同会拒绝合并独立事项、边界串段、人物串段和错误时态', () {
    final sample = samples.first;
    final merged = fixture(sample);
    merged['segments'] = [
      {'text': sample['text']},
    ];
    final people = fixture(sample);
    ((people['events'] as List)[0] as Map)['mentions'] = [
      {'person': 'p0', 'role': 'participant'},
    ];
    final tense = fixture(sample);
    ((tense['events'] as List)[0] as Map)['tense'] = 'planned';
    final boundary = fixture(sample),
        parts = (sample['segments'] as List).cast<String>();
    boundary['segments'] = [
      {'text': '${parts[0]}${parts[1].substring(0, 5)}'},
      {'text': parts[1].substring(5)},
      {'text': parts[2]},
    ];
    for (final raw in [merged, boundary, people, tense]) {
      expect(() => verifySemantics(sample, raw), throwsA(isA<TestFailure>()));
    }
  });
  test('受伤与陪同就医的昨天必须共享：完整原文为正例，拆成四件或漏掉/错挂昨天为反例', () {
    final sample = samples.first;
    verifySemantics(sample, fixture(sample));
    final split = fixture(sample),
        parts = (sample['segments'] as List).cast<String>();
    final injury = parts.last.indexOf('林晓');
    split['segments'] = [
      {'text': parts[0]},
      {'text': parts[1]},
      {'text': parts.last.substring(0, injury)},
      {'text': parts.last.substring(injury)},
    ];
    final noTime = fixture(sample);
    ((noTime['events'] as List)[2] as Map)['time_mentions'] = [];
    final wrongTarget = fixture(sample);
    ((((wrongTarget['events'] as List)[2] as Map)['time_mentions'] as List)
                .single
            as Map)['target'] =
        'other';
    for (final raw in [split, noTime, wrongTarget]) {
      expect(() => verifySemantics(sample, raw), throwsA(isA<TestFailure>()));
    }
  });
  final key = Platform.environment['MODEL_SERVICE_API_KEY'];
  final repeats =
      int.tryParse(Platform.environment['U1_REAL_REPEATS'] ?? '') ?? 1;
  for (var attempt = 1; attempt <= repeats; attempt++) {
    for (final sample in samples) {
      test(
        'U1 真实模型合同 ${sample['id']} 第$attempt次',
        () async {
          final http = ModelHttp();
          addTearDown(http.close);
          final extractor = ModelExtractor(
            http,
            ModelConfig.defaults,
            key: key!,
          );
          final reply = await extractor.extract(
            sample['text'] as String,
            _inputIso,
          );
          expect(reply.error, isNull, reason: '模型服务必须成功返回，不把请求错误当成合同通过');
          final data = reply.raw;
          if (data is Map) {
            final prepared = prepareExtraction(
              sample['text'] as String,
              data,
              extractV3Schema,
            );
            final times = prepared.fatal.isEmpty
                ? (extractionTimes(prepared.payload)['events'] as List)
                      .cast<Map>()
                : <Map>[];
            final segments = (data['segments'] as List).cast<Map>(),
                events = (data['events'] as List).cast<Map>();
            final people = {
              for (final p in data['people'] as List)
                (p as Map)['ref']: p['surface'],
            };
            final actual = [
              for (var i = 0; i < segments.length; i++)
                {
                  'text': segments[i]['text'],
                  'events': [
                    for (final event in events.where((e) => e['segment'] == i))
                      {
                        'tense': event['tense'],
                        'time_mentions': event['time_mentions'],
                        'time': times
                            .where((t) => t['segment'] == i)
                            .firstOrNull,
                        'mentions': [
                          for (final mention in event['mentions'] as List)
                            {
                              'person': people[(mention as Map)['person']],
                              'role': mention['role'],
                            },
                        ],
                      },
                  ],
                },
            ];
            print(
              '[U1 actual] ${sample['id']} #$attempt: ${jsonEncode(actual)}',
            );
          }
          verifySemantics(sample, data);
        },
        skip: key == null || key.trim().isEmpty
            ? '未设置 MODEL_SERVICE_API_KEY，离线不请求模型'
            : false,
        timeout: const Timeout(Duration(minutes: 5)),
      );
    }
  }
}
