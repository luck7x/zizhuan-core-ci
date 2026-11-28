import 'dart:convert';
import 'dart:io';

import 'package:drift/native.dart';
import 'package:test/test.dart';
import 'package:timezone/data/latest.dart' as tzdata;
import 'package:zizhuan_core/infra/src/ai/clients.dart';
import 'package:zizhuan_core/infra/src/ai/envelope.dart';
import 'package:zizhuan_core/legacy/extraction/src/ai/extract_v3_assets.dart';
import 'package:zizhuan_core/infra/src/ai/model_config.dart';
import 'package:zizhuan_core/legacy/extraction/src/ai/model_extractor.dart';
import 'package:zizhuan_core/infra/src/ai/model_call.dart';
import 'package:zizhuan_core/legacy/extraction/src/ai/validate_v3.dart';
import 'package:zizhuan_core/base/src/clock.dart';
import 'package:zizhuan_core/base/src/ids.dart';
import 'package:zizhuan_core/infra/src/db/database.dart';
import 'package:zizhuan_core/legacy/extraction/src/pipeline/queue.dart';
import 'package:zizhuan_core/assembly/assembly.dart';

class FakeModelHttp extends ModelHttp {
  HttpOutcome outcome = HttpOutcome(200, {}, Duration.zero);
  final script = <HttpOutcome>[];
  final calls = <({String method, Uri uri, String bearer, Object? body, Map<String, String> headers})>[];

  @override
  Future<HttpOutcome> postJson(Uri uri, String bearer, Object body,
      {Duration total = const Duration(seconds: 30), Map<String, String> headers = const {}}) async {
    calls.add((method: 'POST', uri: uri, bearer: bearer, body: body, headers: Map.of(headers)));
    return script.isEmpty ? outcome : script.removeAt(0);
  }

  @override
  Future<HttpOutcome> getJson(Uri uri, String bearer,
      {Duration total = const Duration(seconds: 30), Map<String, String> headers = const {}}) async {
    calls.add((method: 'GET', uri: uri, bearer: bearer, body: null, headers: Map.of(headers)));
    return outcome;
  }
}

void main() {
  setUpAll(tzdata.initializeTimeZones);
  late FakeModelHttp http;
  setUp(() => http = FakeModelHttp());
  tearDown(() => http.close());

  Map response(ApiFormat format, {bool truncated = false}) => switch (format) {
    ApiFormat.chat => {'choices': [{'message': {'content': '{"ok":true}'}, 'finish_reason': truncated ? 'length' : 'stop'}]},
    ApiFormat.responses => {'status': truncated ? 'incomplete' : 'completed', 'error': null, 'output': [
      {'type': 'reasoning', 'summary': []},
      {'type': 'message', 'content': [{'type': 'output_text', 'text': '{"ok":'}, {'type': 'output_text', 'text': 'true}'}]},
    ]},
    ApiFormat.messages => {'stop_reason': truncated ? 'max_tokens' : 'tool_use', 'content': [
      {'type': 'text', 'text': 'result'}, {'type': 'tool_use', 'name': 'submit_extraction', 'input': {'ok': true}},
    ]},
  };

  void checkAuth(ApiFormat format, String bearer, Map<String, String> headers) {
    if (format == ApiFormat.messages) {
      expect(bearer, isEmpty);
      expect(headers, {'x-api-key': 'secret', 'anthropic-version': '2023-06-01'});
    } else {
      expect(bearer, 'secret');
      expect(headers, isEmpty);
    }
  }

  for (final format in ApiFormat.values) {
    test('${format.name}：请求结构、认证、修复消息与成功/认证/截断/异常信封映射', () async {
      final cfg = ModelConfig(baseUrl: 'https://provider.example/v1///', format: format, model: 'custom-model');
      final extractor = ModelExtractor(http, cfg, key: 'secret');
      final cases = <({int? status, Object? body, ProviderErrorKind? transport, ProviderErrorKind? expected})>[
        (status: 200, body: response(format), transport: null, expected: null),
        (status: 401, body: {'error': 'bad key'}, transport: null, expected: ProviderErrorKind.auth),
        (status: 403, body: {'error': 'forbidden'}, transport: null, expected: ProviderErrorKind.auth),
        (status: 429, body: {}, transport: null, expected: ProviderErrorKind.rateLimited),
        (status: 503, body: {}, transport: null, expected: ProviderErrorKind.unavailable),
        (status: 200, body: response(format, truncated: true), transport: null, expected: ProviderErrorKind.badResponse),
        (status: 200, body: {'_nonjson': '<html>'}, transport: null, expected: ProviderErrorKind.badResponse),
        (status: 200, body: {}, transport: null, expected: ProviderErrorKind.badResponse),
        (status: 200, body: {'error': {'message': 'upstream failure'}}, transport: null, expected: ProviderErrorKind.unavailable),
        (status: null, body: null, transport: ProviderErrorKind.timeout, expected: ProviderErrorKind.timeout),
      ];
      for (final row in cases) {
        http.outcome = HttpOutcome(row.status, row.body, Duration.zero, row.transport);
        final result = await extractor.extract('今天吃饭。', '2026-11-17T12:00:00+08:00', repairErrors: ['concat != text']);
        expect(result.error, row.expected);
        expect(result.raw, row.expected == null ? {'ok': true} : null);
      }
      final call = http.calls.first, body = call.body as Map;
      final path = switch (format) { ApiFormat.chat => 'chat/completions', ApiFormat.responses => 'responses', ApiFormat.messages => 'messages' };
      expect(call.uri.toString(), 'https://provider.example/v1/$path');
      expect(call.method, 'POST');
      checkAuth(format, call.bearer, call.headers);
      expect(body['model'], 'custom-model');
      expect(body['temperature'], 0);
      final messages = (body[format == ApiFormat.responses ? 'input' : 'messages'] as List).cast<Map>();
      expect(messages.last['content'], contains('concat != text'));
      expect(messages.any((m) => (m['content'] as String).contains('今天吃饭。')), isTrue);
      switch (format) {
        case ApiFormat.chat:
          expect(body['max_tokens'], 2048);
          expect(body['reasoning_effort'], 'none');
          expect(messages.first, {'role': 'system', 'content': extractV3Prompt});
          expect(body['response_format'], {'type': 'json_schema', 'json_schema': {'name': extractV3PromptVersion, 'strict': true, 'schema': extractV3Schema}});
        case ApiFormat.responses:
          expect(body['max_output_tokens'], 2048);
          expect(body['instructions'], extractV3Prompt);
          expect(body['text'], {'format': {'type': 'json_schema', 'name': extractV3PromptVersion, 'strict': true, 'schema': extractV3Schema}});
        case ApiFormat.messages:
          expect(body['max_tokens'], 2048);
          expect(body['system'], extractV3Prompt);
          expect(((body['tools'] as List).single as Map)['input_schema'], extractV3Schema);
          expect(((body['tools'] as List).single as Map)['name'], 'submit_extraction');
          expect(body['tool_choice'], {'type': 'tool', 'name': 'submit_extraction'});
      }
    });
  }

  test('结构化参数遇到 200 上游错误时降级一次，schema 入提示；围栏与后续文字只取首个完整对象', () async {
    const upstream = {'error': {'message': 'standard text sync exhausted all local candidates', 'type': 'server_error', 'code': 'upstream_error', 'upstream_status': 503}};
    expect(classifyModelHttp(200, upstream), ProviderErrorKind.unavailable);
    final expected = {'ok': true, 'note': '字符串内有 }、引号" 和反斜杠\\', 'nested': {'value': 1}};
    final content = ' \n```json\n${jsonEncode(expected)}\n```\n后续文字 {"ignored":true}';
    for (final format in [ApiFormat.chat, ApiFormat.responses]) {
      final cfg = ModelConfig(baseUrl: 'https://provider.example/v1', format: format, model: 'gpt-oss-120b-medium');
      final extractor = ModelExtractor(http, cfg, key: 'secret');
      http.script.addAll([
        HttpOutcome(200, upstream, Duration.zero),
        HttpOutcome(200, format == ApiFormat.chat
            ? {'choices': [{'message': {'content': content}, 'finish_reason': 'stop'}]}
            : {'status': 'completed', 'output': [{'type': 'message', 'content': [{'type': 'output_text', 'text': content}]}]}, Duration.zero),
      ]);
      var at = http.calls.length;
      final result = await extractor.extract('今天吃饭。', '2026-11-17T12:00:00+08:00', repairErrors: ['concat != text']);
      expect(result.error, isNull);
      expect(result.raw, expected);
      expect(http.calls.length - at, 2);
      final first = http.calls[at].body as Map, second = http.calls[at + 1].body as Map;
      final String prompt;
      if (format == ApiFormat.chat) {
        expect(first, contains('response_format'));
        expect(second, isNot(contains('response_format')));
        prompt = (((second['messages'] as List).first as Map)['content'] as String);
      } else {
        expect(first, contains('text'));
        expect(second, isNot(contains('text')));
        prompt = second['instructions'] as String;
      }
      expect(prompt, startsWith(extractV3Prompt));
      expect(prompt, contains(jsonEncode(extractV3Schema)));
      expect(prompt, contains('只输出一个符合该 schema 的 JSON 对象，不要其它文字'));
      final messages = (second[format == ApiFormat.chat ? 'messages' : 'input'] as List).cast<Map>();
      expect(messages.last['content'], contains('concat != text'));
      // 无记忆；下一次仍先请求结构化输出，第二次失败原样返回且不能再发第三次。
      http.script.addAll([HttpOutcome(200, upstream, Duration.zero), HttpOutcome(400, {}, Duration.zero)]);
      at = http.calls.length;
      expect((await extractor.extract('今天吃饭。', '2026-11-17T12:00:00+08:00')).error, ProviderErrorKind.badRequest);
      expect(http.calls.length - at, 2);
      expect(http.calls[at].body as Map, contains(format == ApiFormat.chat ? 'response_format' : 'text'));
    }
    // 可选实测只传回日记与模型结果，不传密钥；在 Windows 对真实响应运行同一 Dart 校验器。
    final live = Platform.environment['ZIZHUAN_COMPAT_PROBE'];
    if (live != null) {
      final sample = jsonDecode(utf8.decode(base64Decode(live))) as Map;
      final checked = classifyV3(sample['text'] as String, sample['raw'], extractV3Schema);
      expect(checked.fatal, isEmpty, reason: '真实 gpt-oss 响应');
      expect(checked.dropped, isEmpty, reason: '真实 gpt-oss 响应');
    }
  });

  test('认证错误直接返回，不发送降级请求', () async {
    for (final format in [ApiFormat.chat, ApiFormat.responses]) {
      final extractor = ModelExtractor(http, ModelConfig(baseUrl: 'https://provider.example/v1', format: format, model: 'gpt-oss-120b-medium'), key: 'secret');
      http.outcome = HttpOutcome(401, {'error': 'bad key'}, Duration.zero);
      final at = http.calls.length;
      expect((await extractor.extract('今天吃饭。', '2026-11-17T12:00:00+08:00')).error, ProviderErrorKind.auth);
      expect(http.calls.length - at, 1);
    }
  });

  test('listModels：三种格式的 GET、认证和列表解析；失败携带 ProviderErrorKind', () async {
    for (final format in ApiFormat.values) {
      final cfg = ModelConfig(baseUrl: 'https://provider.example/v1/', format: format, model: 'unused');
      http.outcome = HttpOutcome(200, {'data': [{'id': 'm1'}, {'id': 'm2'}]}, Duration.zero);
      expect(await listModels(http, cfg, 'secret'), ['m1', 'm2']);
      final call = http.calls.last;
      expect(call.uri.toString(), 'https://provider.example/v1/models');
      expect(call.method, 'GET');
      expect(call.body, isNull);
      checkAuth(format, call.bearer, call.headers);
    }
    for (final row in [
      (status: 401, body: <String, Object?>{}, expected: ProviderErrorKind.auth),
      (status: 200, body: <String, Object?>{'data': [{}]}, expected: ProviderErrorKind.badResponse),
      (status: 503, body: <String, Object?>{}, expected: ProviderErrorKind.unavailable),
    ]) {
      http.outcome = HttpOutcome(row.status, row.body, Duration.zero);
      await expectLater(listModels(http, ModelConfig.defaults, 'secret'), throwsA(isA<ModelServiceException>().having((e) => e.kind, 'kind', row.expected)));
    }
  });

  test('ModelConfig JSON 往返、缺字段默认；hash 规范尾斜杠并区分地址/格式/模型，不含密钥', () {
    const cfg = ModelConfig(baseUrl: 'https://provider.example/v1', format: ApiFormat.responses, model: 'm1');
    expect(ModelConfig.fromJson(cfg.toJson()).toJson(), cfg.toJson());
    expect(ModelConfig.fromJson({}).toJson(), ModelConfig.defaults.toJson());
    expect(ModelConfig.fromJson({'model': 'custom'}).toJson(), {...ModelConfig.defaults.toJson(), 'model': 'custom'});
    expect(ModelConfig.fromJson({'format': 'unknown'}).format, ModelConfig.defaults.format);
    expect(extractionConfigHash(const ModelConfig(baseUrl: 'https://provider.example/v1///', format: ApiFormat.responses, model: 'm1')), extractionConfigHash(cfg));
    expect(extractionConfigHash(const ModelConfig(baseUrl: 'https://other.example/v1', format: ApiFormat.responses, model: 'm1')), isNot(extractionConfigHash(cfg)));
    expect(extractionConfigHash(const ModelConfig(baseUrl: 'https://provider.example/v1', format: ApiFormat.chat, model: 'm1')), isNot(extractionConfigHash(cfg)));
    expect(extractionConfigHash(const ModelConfig(baseUrl: 'https://provider.example/v1', format: ApiFormat.responses, model: 'm2')), isNot(extractionConfigHash(cfg)));
  });

  test('新任务与首次领取的 run 使用 settings 配置 hash；改配置不自动改动或重跑旧任务', () async {
    final db = AppDb(NativeDatabase.memory());
    addTearDown(() => db.close());
    final s = assembledStore(db, FakeClock(DateTime.utc(2026, 11, 17).millisecondsSinceEpoch), newId: sequentialIds('config'));
    final cards = cardCommands(s), queue = JobQueue(s);
    final first = await cards.writeCard('第一张。');
    final job1 = (await queue.claim())!;
    expect((await s.q('SELECT config_hash FROM analysis_runs WHERE id=?', [job1.runId])).single['config_hash'], extractionConfigHash(ModelConfig.defaults));
    const cfg = ModelConfig(baseUrl: 'https://new.example/v1', format: ApiFormat.messages, model: 'new-model');
    await s.x('INSERT INTO settings (name,value_json) VALUES (?,?)', [ModelConfig.settingName, jsonEncode(cfg.toJson())]);
    expect(await s.q('SELECT id FROM processing_jobs WHERE subject_id=?', [first]), [{'id': job1.id}]);
    expect((await s.q('SELECT config_hash FROM processing_jobs WHERE id=?', [job1.id])).single['config_hash'], extractionConfigHash(ModelConfig.defaults));
    await cards.writeCard('第二张。');
    final job2 = (await queue.claim())!;
    expect((await s.q('SELECT config_hash FROM processing_jobs WHERE id=?', [job2.id])).single['config_hash'], extractionConfigHash(cfg));
    expect((await s.q('SELECT config_hash FROM analysis_runs WHERE id=?', [job2.runId])).single['config_hash'], extractionConfigHash(cfg));
  });
}
