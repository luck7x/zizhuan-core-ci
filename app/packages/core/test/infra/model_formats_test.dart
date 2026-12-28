import 'dart:convert';

import 'package:test/test.dart';
import 'package:zizhuan_core/infra/src/ai/clients.dart';
import 'package:zizhuan_core/infra/src/ai/envelope.dart';
import 'package:zizhuan_core/infra/src/ai/model_config.dart';
import 'package:zizhuan_core/infra/src/ai/model_call.dart';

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

  const prompt = '只输出 JSON。', schema = {'type': 'object'}, schemaName = 'test_v1';
  ModelCall modelOf(ModelConfig cfg) => ModelCall(http, cfg, key: 'secret', systemPrompt: prompt, jsonSchema: schema, schemaName: schemaName,
      noToolUseWaits: const [Duration.zero, Duration.zero, Duration.zero]);
  List<Map<String, Object?>> messages({bool repair = false}) => [
        {'role': 'user', 'content': '今天吃饭。'},
        if (repair) {'role': 'user', 'content': '上一次没通过：concat != text'},
      ];

  void checkAuth(ApiFormat format, String bearer, Map<String, String> headers) {
    if (format == ApiFormat.messages) {
      expect(bearer, isEmpty);
      expect(headers, {'x-api-key': 'secret', 'anthropic-version': '2023-06-01'});
    } else {
      expect(bearer, 'secret');
      expect(headers, isEmpty);
    }
  }

  test('回复被输出上限截断：上限翻倍当场再发一次（最多 32000）；Chat 格式正文为空但产出了 token 也算截断，一个 token 都没有的空回复不算', () async {
    for (final format in ApiFormat.values) {
      final cfg = ModelConfig(baseUrl: 'https://provider.example/v1', format: format, model: 'm');
      http.calls.clear();
      http.script.addAll([HttpOutcome(200, response(format, truncated: true), Duration.zero), HttpOutcome(200, response(format), Duration.zero)]);
      expect((await modelOf(cfg).request(messages())).raw, {'ok': true}, reason: format.name);
      final key = format == ApiFormat.responses ? 'max_output_tokens' : 'max_tokens';
      expect([for (final c in http.calls) (c.body as Map)[key]], format == ApiFormat.messages ? [8192, 16384] : [2048, 4096], reason: format.name);
    }
    final chat = ModelConfig(baseUrl: 'https://provider.example/v1', format: ApiFormat.chat, model: 'm');
    Map empty(int used) => {'choices': [{'message': {'content': ''}, 'finish_reason': 'stop'}], 'usage': {'completion_tokens': used}};
    http.calls.clear();
    http.script.addAll([HttpOutcome(200, empty(2048), Duration.zero), HttpOutcome(200, response(ApiFormat.chat), Duration.zero)]);
    expect((await modelOf(chat).request(messages())).raw, {'ok': true});
    http.calls.clear();
    http.script.add(HttpOutcome(200, empty(0), Duration.zero));
    expect((await modelOf(chat).request(messages())).error, ProviderErrorKind.badResponse);
    expect(http.calls, hasLength(1), reason: '服务静默拦掉的空回复：加大上限没用，交给候选链 / 任务队列');
  });

  for (final format in ApiFormat.values) {
    test('${format.name}：请求结构、认证、修复消息与成功/认证/截断/异常信封映射', () async {
      final cfg = ModelConfig(baseUrl: 'https://provider.example/v1///', format: format, model: 'custom-model');
      final model = modelOf(cfg);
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
        final result = await model.requestWithFallback(messages(repair: true));
        expect(result.error, row.expected);
        expect(result.raw, row.expected == null ? {'ok': true} : null);
      }
      final call = http.calls.first, body = call.body as Map;
      final path = switch (format) { ApiFormat.chat => 'chat/completions', ApiFormat.responses => 'responses', ApiFormat.messages => 'messages' };
      expect(call.uri.toString(), 'https://provider.example/v1/$path');
      expect(call.method, 'POST');
      checkAuth(format, call.bearer, call.headers);
      expect(body['model'], 'custom-model');
      expect(body.containsKey('temperature'), isFalse, reason: '都不发 temperature（新一代模型不收非默认值）');
      final sent = (body[format == ApiFormat.responses ? 'input' : 'messages'] as List).cast<Map>();
      expect(sent.last['content'], contains('concat != text'));
      expect(sent.any((m) => (m['content'] as String).contains('今天吃饭。')), isTrue);
      switch (format) {
        case ApiFormat.chat:
          expect(body['max_tokens'], 2048);
          expect(body['reasoning_effort'], 'none');
          expect(sent.first, {'role': 'system', 'content': prompt});
          expect(body['response_format'], {'type': 'json_schema', 'json_schema': {'name': schemaName, 'strict': true, 'schema': schema}});
        case ApiFormat.responses:
          expect(body['max_output_tokens'], 2048);
          expect(body['instructions'], prompt);
          expect(body['text'], {'format': {'type': 'json_schema', 'name': schemaName, 'strict': true, 'schema': schema}});
        case ApiFormat.messages:
          expect(body['max_tokens'], 8192, reason: '给思考留余量的下限');
          expect(body['system'], '$prompt\n\n完成后调用 submit_extraction 工具提交结果，不要输出其它文字。');
          expect((body['tools'] as List).single, {'name': 'submit_extraction', 'description': '提交结构化结果', 'input_schema': schema, 'strict': true});
          expect(body['tool_choice'], {'type': 'auto'}, reason: 'Sonnet 5.5、Opus 5.5、Fable 5.1 拒绝强制工具调用');
          expect(body.containsKey('thinking'), isFalse, reason: '思考保持模型默认');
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
      final model = modelOf(cfg);
      http.script.addAll([
        HttpOutcome(200, upstream, Duration.zero),
        HttpOutcome(200, format == ApiFormat.chat
            ? {'choices': [{'message': {'content': content}, 'finish_reason': 'stop'}]}
            : {'status': 'completed', 'output': [{'type': 'message', 'content': [{'type': 'output_text', 'text': content}]}]}, Duration.zero),
      ]);
      var at = http.calls.length;
      final result = await model.requestWithFallback(messages(repair: true));
      expect(result.error, isNull);
      expect(result.raw, expected);
      expect(http.calls.length - at, 2);
      final first = http.calls[at].body as Map, second = http.calls[at + 1].body as Map;
      final String fallback;
      if (format == ApiFormat.chat) {
        expect(first, contains('response_format'));
        expect(second, isNot(contains('response_format')));
        fallback = (((second['messages'] as List).first as Map)['content'] as String);
      } else {
        expect(first, contains('text'));
        expect(second, isNot(contains('text')));
        fallback = second['instructions'] as String;
      }
      expect(fallback, startsWith(prompt));
      expect(fallback, contains(jsonEncode(schema)));
      expect(fallback, contains('只输出一个符合该 schema 的 JSON 对象，不要其它文字'));
      final sent = (second[format == ApiFormat.chat ? 'messages' : 'input'] as List).cast<Map>();
      expect(sent.last['content'], contains('concat != text'));
      // 无记忆；下一次仍先请求结构化输出，第二次失败原样返回且不能再发第三次。
      http.script.addAll([HttpOutcome(200, upstream, Duration.zero), HttpOutcome(400, {}, Duration.zero)]);
      at = http.calls.length;
      expect((await model.requestWithFallback(messages())).error, ProviderErrorKind.badRequest);
      expect(http.calls.length - at, 2);
      expect(http.calls[at].body as Map, contains(format == ApiFormat.chat ? 'response_format' : 'text'));
    }
  });

  test('模型用不了（下线、名字不对）单独分类；别的上游错误仍是暂时不可用（2026-12-12）', () {
    expect(classifyModelHttp(503, {'type': 'error', 'error': {'message': '没有可用提供商支持模型 claude-haiku-4-5-20251001 的同步请求', 'type': 'overloaded_error'}}),
        ProviderErrorKind.modelUnavailable);
    expect(classifyModelHttp(200, {'error': {'message': '当前分组 default 下对于模型 x 无可用渠道'}}), ProviderErrorKind.modelUnavailable);
    expect(classifyModelHttp(404, {'error': {'message': 'The model `gpt-x` does not exist or you do not have access to it.'}}), ProviderErrorKind.modelUnavailable);
    expect(classifyChat(200, {'error': {'message': 'model_not_found'}}), ProviderErrorKind.modelUnavailable);
    expect(classifyModelHttp(200, {'type': 'error', 'error': {'message': 'standard text sync exhausted all local candidates', 'type': 'overloaded_error'}}),
        ProviderErrorKind.unavailable);
    expect(classifyModelHttp(503, {}), ProviderErrorKind.unavailable);
    // 一时性的说法不算模型用不了；结构化的 model_not_found 直接算（2026-12-13）
    expect(classifyModelHttp(503, {'error': {'message': '当前分组 default 下对于模型 x 无可用渠道，正在冷却，请稍后再试'}}), ProviderErrorKind.unavailable);
    expect(classifyModelHttp(503, {'error': {'message': 'No available channel for model x, temporarily cooling down'}}), ProviderErrorKind.unavailable);
    expect(classifyModelHttp(400, {'error': {'code': 'model_not_found', 'message': 'invalid model'}}), ProviderErrorKind.modelUnavailable);
  });

  test('Messages 没遵守强制工具调用：文字里有 JSON 就用；没有就稍等重发，最多重发三次，都没有算内容不完整（2026-12-13、12-14）', () async {
    final model = ModelCall(http, const ModelConfig(baseUrl: 'https://p.example/v1', format: ApiFormat.messages, model: 'm'),
        key: 'secret', systemPrompt: prompt, jsonSchema: schema, schemaName: schemaName, noToolUseWaits: const [Duration.zero, Duration.zero, Duration.zero]);
    HttpOutcome reply(List<Map> content) => HttpOutcome(200, {'stop_reason': 'end_turn', 'content': content}, Duration.zero);
    final thinking = {'type': 'thinking', 'thinking': '想一想'};
    http.script.add(reply([thinking, {'type': 'text', 'text': '结果如下：```json\n{"ok": true}\n```'}]));
    var r = await model.request(messages());
    expect([r.error, r.raw], [isNull, {'ok': true}]);
    expect(http.calls, hasLength(1));
    http.script.addAll([reply([thinking, {'type': 'text', 'text': '我来看看这张卡。'}]), reply([thinking, {'type': 'tool_use', 'name': 'submit_extraction', 'input': {'ok': 2}}])]);
    r = await model.requestWithFallback(messages());
    expect([r.error, r.raw], [isNull, {'ok': 2}]);
    expect(http.calls, hasLength(3));
    // 坏渠道：丢了系统提示和工具，只回空文字，连着几次
    final empty = reply([{'type': 'text', 'text': ''}]);
    http.script.addAll([empty, empty, empty, reply([{'type': 'tool_use', 'name': 'submit_extraction', 'input': {'ok': true}}])]);
    r = await model.request(messages());
    expect([r.error, r.raw], [isNull, {'ok': true}]);
    expect(http.calls, hasLength(7), reason: '连着三次空回复，第四次拿到');
    http.script.addAll([empty, empty, empty, empty]);
    r = await model.request(messages());
    expect([r.error, r.raw], [ProviderErrorKind.badResponse, isNull]);
    expect(http.calls, hasLength(11), reason: '最多重发三次');
    // 工具被渠道丢了：重发改成直接写 JSON，不再要工具（2026-12-27：经一家网关的 opus 每次都这样）
    final [first, second, ...] = [for (final c in http.calls.skip(7)) c.body as Map];
    expect([first.containsKey('tools'), second.containsKey('tools'), second.containsKey('tool_choice')], [true, false, false]);
    expect(second['system'], allOf(startsWith(prompt), contains(jsonEncode(schema)), endsWith('不要其它文字。')));
    // 整份结果外面又包了一层工具名：剥掉
    http.script.add(reply([{'type': 'tool_use', 'name': 'submit_extraction', 'input': {'submit_extraction': '{"ok": true}'}}]));
    expect((await model.request(messages())).raw, {'ok': true});
  });

  test('Messages 遇到 5xx（上游 502）当场稍等重发；chat 格式不重发（走降级）；strict 工具去掉不支持的约束（2026-12-14）', () async {
    final model = ModelCall(http, const ModelConfig(baseUrl: 'https://p.example/v1', format: ApiFormat.messages, model: 'm'),
        key: 'k', systemPrompt: prompt, jsonSchema: const {'type': 'object', 'properties': {'xs': {'type': 'array', 'maxItems': 5, 'items': {'type': 'string', 'minLength': 1}}},
          'required': ['xs'], 'additionalProperties': false}, schemaName: schemaName, noToolUseWaits: const [Duration.zero, Duration.zero, Duration.zero]);
    final bad = HttpOutcome(502, {'error': 'upstream request failed'}, Duration.zero);
    http.script.addAll([bad, bad, HttpOutcome(200, {'stop_reason': 'tool_use', 'content': [{'type': 'tool_use', 'name': 'submit_extraction', 'input': {'xs': []}}]}, Duration.zero)]);
    final r = await model.request(messages());
    expect([r.error, r.raw], [isNull, {'xs': []}]);
    expect(http.calls, hasLength(3));
    expect(((http.calls.first.body as Map)['tools'] as List).single['input_schema'],
        {'type': 'object', 'properties': {'xs': {'type': 'array', 'items': {'type': 'string'}}}, 'required': ['xs'], 'additionalProperties': false});
    http.script.addAll([bad, bad, bad, bad]);
    expect((await model.request(messages())).error, ProviderErrorKind.unavailable);
    expect(http.calls, hasLength(7), reason: '最多重发三次');
    http.calls.clear();
    http.script.add(bad);
    http.outcome = HttpOutcome(200, {'choices': [{'message': {'content': '{"ok":true}'}, 'finish_reason': 'stop'}]}, Duration.zero);
    final chat = modelOf(const ModelConfig(baseUrl: 'https://p.example/v1', format: ApiFormat.chat, model: 'm'));
    expect((await chat.requestWithFallback(messages())).raw, {'ok': true});
    expect(http.calls, hasLength(2), reason: 'chat 格式 5xx 走一次降级，不当场重发');
  });

  test('没拿到结构化结果时，重发前按默认间隔等一下（错开连着出错的渠道）', () {
    expect(defaultNoToolUseWaits, const [Duration(milliseconds: 400), Duration(seconds: 1), Duration(seconds: 2)]);
  });

  test('测试连接要模型真的回复：交对了才算通过；没回、用不了、交错了都说清楚（2026-12-13）', () async {
    for (final format in ApiFormat.values) {
      http.calls.clear();
      http.outcome = HttpOutcome(200, switch (format) {
        ApiFormat.chat => {'choices': [{'message': {'content': '{"ok":true}'}, 'finish_reason': 'stop'}]},
        ApiFormat.responses => {'status': 'completed', 'output': [{'type': 'message', 'content': [{'type': 'output_text', 'text': '{"ok":true}'}]}]},
        ApiFormat.messages => {'stop_reason': 'tool_use', 'content': [{'type': 'thinking', 'thinking': '…'}, {'type': 'tool_use', 'name': 'submit_extraction', 'input': {'ok': true}}]},
      }, Duration.zero);
      final cfg = ModelConfig(baseUrl: 'https://p.example/v1', format: format, model: 'm');
      expect((await testModel(http, cfg, 'k')).error, isNull, reason: format.name);
      expect(http.calls.single.method, 'POST', reason: '真的发了一次模型请求，不是只拉列表');
    }
    const cfg = ModelConfig(baseUrl: 'https://p.example/v1', format: ApiFormat.messages, model: 'old');
    http.outcome = HttpOutcome(503, {'type': 'error', 'error': {'message': '没有可用提供商支持模型 old 的同步请求', 'type': 'overloaded_error'}}, Duration.zero);
    expect((await testModel(http, cfg, 'k')).error, ProviderErrorKind.modelUnavailable);
    http.outcome = HttpOutcome(200, {'stop_reason': 'tool_use', 'content': [{'type': 'tool_use', 'name': 'submit_extraction', 'input': {'ok': false}}]}, Duration.zero);
    expect((await testModel(http, cfg, 'k')).error, ProviderErrorKind.badResponse, reason: '交错了不算通过');
    http.outcome = HttpOutcome(401, {'error': 'bad key'}, Duration.zero);
    expect((await testModel(http, cfg, 'k')).error, ProviderErrorKind.auth);
  });

  test('认证错误直接返回，不发送降级请求', () async {
    for (final format in [ApiFormat.chat, ApiFormat.responses]) {
      final model = modelOf(ModelConfig(baseUrl: 'https://provider.example/v1', format: format, model: 'gpt-oss-120b-medium'));
      http.outcome = HttpOutcome(401, {'error': 'bad key'}, Duration.zero);
      final at = http.calls.length;
      expect((await model.requestWithFallback(messages())).error, ProviderErrorKind.auth);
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

  test('ModelConfig JSON 往返、缺字段默认', () {
    const cfg = ModelConfig(baseUrl: 'https://provider.example/v1', format: ApiFormat.responses, model: 'm1');
    expect(ModelConfig.fromJson(cfg.toJson()).toJson(), cfg.toJson());
    expect(ModelConfig.fromJson({}).toJson(), ModelConfig.defaults.toJson());
    expect(ModelConfig.fromJson({'model': 'custom'}).toJson(), {...ModelConfig.defaults.toJson(), 'model': 'custom'});
    expect(ModelConfig.fromJson({'format': 'unknown'}).format, ModelConfig.defaults.format);
  });

}
