// 三种接口格式的结构化调用：请求体组装、发送、返回解析；结构化参数被拒时可降级一次（docs/02 §5）。
// 业务校验、修复与队列重试由各模块自己负责。由原 ai/model_extractor.dart 拆出（architecture §4.1），行为与请求字节不变。
import 'dart:convert';

import 'clients.dart';
import 'envelope.dart';
import 'live_calls.dart';
import 'model_config.dart';
import 'model_route.dart';

/// 一次调用的结果：失败时 error 非空；成功时 raw 是解析出的 JSON 对象（未校验）。
typedef ModelReply = ({ProviderErrorKind? error, Object? raw});

const _tool = 'submit_extraction';

/// Messages 格式的调用方式（2026-12-14 按官方文档改，对照实验见 docs/经验/08-项目现状.md §3）：
/// - 不发 temperature：Haiku 5.5 / Sonnet 5.5 只收默认值，Opus 5.5、Fable、Sonnet 5、Opus 5 根本不收，中转收到后行为不定（502 或空回复）；
/// - 不强制调用工具：Sonnet 5.5、Opus 5.5、Fable 5.1 拒绝 tool_choice tool/any，改用 auto + strict，并在系统提示末尾点名要它调用；
///   structured outputs（output_config.format）中转常常不往下传，不用；
/// - 思考保持模型默认（新模型默认开着、有的关不掉），max_tokens 至少 [_messagesMinTokens]，给思考留余量。
/// 实测（直连上游与经网关各 6 次 + 抽关系 2 次）：Sonnet 5.5、Opus 5.5、Sonnet 5、Opus 5、经网关的 Fable 5.1 全部通过，
/// Haiku 5.5 偶尔落到那条丢工具的渠道，由下面的重发兜住。
const _toolInstruction = '完成后调用 $_tool 工具提交结果，不要输出其它文字。';
const _messagesMinTokens = 8192;

/// 中转不执行 strict，模型有时把数组或对象写成 JSON 字符串（ai-roles §8.3、2026-12-15 实验）：能完整解析成数组 / 对象的字符串先解开，
/// 各任务的校验照常进行。解析不了的字符串原样保留。
Object? decodeStringified(Object? x) {
  if (x is String) {
    final s = x.trim();
    if (s.length >= 2 && ((s.startsWith('[') && s.endsWith(']')) || (s.startsWith('{') && s.endsWith('}')))) {
      try {
        final v = jsonDecode(s);
        if (v is List || v is Map) return decodeStringified(v);
      } on FormatException {
        return x;
      }
    }
    return x;
  }
  if (x is Map) return {for (final MapEntry(:key, :value) in x.entries) key: decodeStringified(value)};
  if (x is List) return [for (final v in x) decodeStringified(v)];
  return x;
}

/// 有的模型把整份结果又包了一层工具名（{"submit_extraction": {…}}，2026-12-27 实测 haiku 经网关偶尔这样）：剥掉。
Object? _unwrapped(Object? x) => x is Map && x.length == 1 && x[_tool] is Map ? x[_tool] : x;

/// strict 工具不支持的约束（数值、字符串长度、数组个数等）：发送前去掉，由调用方的校验兜住。
const _unsupportedSchemaKeys = {'minLength', 'maxLength', 'minimum', 'maximum', 'exclusiveMinimum', 'exclusiveMaximum', 'multipleOf', 'pattern',
  'minItems', 'maxItems', 'uniqueItems'};

Object? _strictSchema(Object? s) => switch (s) {
      final Map m => {for (final MapEntry(:key, :value) in m.entries) if (!_unsupportedSchemaKeys.contains(key)) key: _strictSchema(value)},
      final List l => [for (final x in l) _strictSchema(x)],
      _ => s,
    };

/// Messages 格式这次没拿到工具调用、文字里也没有 JSON（[ModelCall] 内部用，不会交给调用方）。
final _noToolUse = Object();
// 回复被输出上限截断（推理型模型的思考也占输出额度）：[_sendStructured] 把上限翻倍再发一次。两个哨兵不能写成 const——相同的常量会合并成同一个对象
final _truncated = Object();
const _maxTokensCap = 32000;
Map<String, String> _headers(ModelConfig cfg, String key) => cfg.format == ApiFormat.messages
    ? {'x-api-key': key, 'anthropic-version': '2023-06-01'} : const {};
String _bearer(ModelConfig cfg, String key) => cfg.format == ApiFormat.messages ? '' : key;
Uri _endpoint(ModelConfig cfg, String path) => Uri.parse('${cfg.baseUrl.replaceAll(RegExp(r'/+$'), '')}/$path');

/// "输入时间 + 原文"的用户消息；有校验错误时追加一条修复要求。
List<Map<String, Object?>> cardMessages(String text, String inputIso, {List<String> repairErrors = const []}) => [
      {'role': 'user', 'content': '卡片输入时间：$inputIso\n卡片原文：$text'},
      if (repairErrors.isNotEmpty)
        {'role': 'user', 'content': '上一次的输出没有通过校验，请修正后重新输出完整的 JSON。错误：\n${repairErrors.map((e) => '- $e').join('\n')}'},
    ];

/// 没拿到结构化结果时的重发间隔：三次，越等越久（坏渠道的失败会连着出现，稍等能错开）。
const defaultNoToolUseWaits = [Duration(milliseconds: 400), Duration(seconds: 1), Duration(seconds: 2)];

class ModelCall {
  ModelCall(this.http, this.cfg,
      {required this.key, required this.systemPrompt, required this.jsonSchema, required this.schemaName, this.beforeRequest,
      this.maxTokens = 2048, this.reasoningEffort = 'none', this.timeout = const Duration(seconds: 120), this.noToolUseWaits = defaultNoToolUseWaits,
      this.fallbacks = const [], this.maxRateLimitWait = const Duration(seconds: 60)});
  final ModelHttp http;
  final ModelConfig cfg; // 主服务、这一类的主模型
  final String key;
  final List<ModelEndpoint> fallbacks; // 主模型彻底失败后依次试（主服务备用模型、备用服务），docs/ai-service-plan.md §2
  final Duration maxRateLimitWait; // 429 时原地等多久（服务器给的 Retry-After，没给按 5 秒，不超过这个）
  final String systemPrompt, schemaName;
  final Map jsonSchema;
  final Future<void> Function()? beforeRequest;
  final int maxTokens;
  final String? reasoningEffort; // 只用于 Chat Completions；null = 不发这个字段（模型名自带思考档位时）
  final Duration timeout;
  final List<Duration> noToolUseWaits; // Messages 格式没拿到结构化结果时，每次重发前等多久（几次重发就几项）

  /// 不做结构化参数被拒时的降级，返修与重试由调用方自己控制。
  Future<ModelReply> request(List<Map<String, Object?>> messages) => _route((ep) {
        final (path, body) = _body(messages, ep);
        return _sendStructured(path, body, ep);
      });

  /// 按候选链试（docs/ai-service-plan.md §2）：前一个彻底失败才试下一个；认证 / 欠费 / 被拦截时这个服务的其余候选跳过；
  /// 彻底失败过的候选短时间内先跳过（链上只剩它时照试）。全部失败：主服务认证类错误优先交出（调用方据此暂停服务），
  /// 备用服务的认证类错误不让主服务暂停，按"服务不可用"交出。只有一个候选时和原来完全一样。
  Future<ModelReply> _route(Future<ModelReply> Function(ModelEndpoint ep) one) async {
    final live = _live = liveCalls.begin(schemaName); // 界面上看得到它走到哪一步了
    try {
      return await _tryAll(one);
    } finally {
      liveCalls.end(live);
    }
  }

  late LiveCall _live;

  /// 稍等一下再发，并说一声在等什么。
  Future<void> _pause(Duration wait, ProviderErrorKind? why) {
    _live
      ..error = why
      ..resumeMs = DateTime.now().millisecondsSinceEpoch + wait.inMilliseconds;
    liveCalls.phase(_live, LivePhase.pausing);
    return Future<void>.delayed(wait);
  }

  Future<ModelReply> _tryAll(Future<ModelReply> Function(ModelEndpoint ep) one) async {
    final eps = [ModelEndpoint(service: 'main', cfg: cfg, key: key), ...fallbacks];
    final down = <String>{};
    ModelReply? last;
    ModelEndpoint? lastEp;
    ProviderErrorKind? mainDown;
    for (final (i, ep) in eps.indexed) {
      if (down.contains(ep.service)) continue;
      final more = eps.skip(i + 1).any((e) => !down.contains(e.service));
      if (more && modelRoute.skipped(ep)) continue;
      final r = await one(ep);
      if (r.error == null) {
        modelRoute.clear(ep);
        return r;
      }
      if (eps.length > 1) modelRoute.trip(ep);
      if (serviceDown(r.error)) {
        down.add(ep.service);
        if (ep.service == 'main') mainDown ??= r.error;
      }
      last = r;
      lastEp = ep;
    }
    if (mainDown != null) return (error: mainDown, raw: null);
    if (serviceDown(last!.error) && lastEp!.service != 'main') return (error: ProviderErrorKind.unavailable, raw: null);
    return last;
  }

  /// 有的中转渠道不一定遵守工具调用（2026-12-13 实测：一个渠道 16 次里 6 次只回 thinking + 文字；
  /// 2026-12-14 实测：上游中转的一条 haiku 渠道约三分之一的请求丢了系统提示和工具、只回空文字，而且会连着出现，网关选不开它；
  /// 上游还会偶尔回 502 "upstream request failed"）：Messages 格式没拿到结构化结果、或服务暂时不可用（5xx）时，稍等一下当场再发，
  /// 最多重发 [noToolUseWaits] 那么多次（空回复只耗几个输出 token）；都不行，交给调用方（它们自己返修、退避）。
  Future<ModelReply> _sendStructured(String path, Map<String, Object?> body, ModelEndpoint ep) async {
    bool again(ModelReply r) => identical(r.raw, _noToolUse) || (ep.cfg.format == ApiFormat.messages && r.error == ProviderErrorKind.unavailable);
    var r = await _send(path, body, ep);
    for (final wait in noToolUseWaits) {
      if (!again(r)) break;
      await _pause(wait, r.error);
      // 工具被渠道丢了（2026-12-27 实测：经一家网关的 opus 每次都这样）：重发改成直接写 JSON，不再要工具
      if (identical(r.raw, _noToolUse)) body = {...body, 'system': _plainPrompt}..remove('tools')..remove('tool_choice');
      r = await _send(path, body, ep);
    }
    if (r.error == ProviderErrorKind.rateLimited) {
      // 被限流（App 的几个执行者一起打过去、或上游限速）：按服务器说的等一会儿原地再试一次；还不行再交给候选链 / 任务队列
      final wait = Duration(seconds: _retryAfter ?? 5);
      await _pause(wait < maxRateLimitWait ? wait : maxRateLimitWait, r.error);
      r = await _send(path, body, ep);
    }
    if (identical(r.raw, _truncated)) {
      // 被输出上限截断：上限翻倍（最多 [_maxTokensCap]）当场再发一次；模型不收这么大的上限时，错误照常交给候选链 / 任务队列
      final key = body.containsKey('max_output_tokens') ? 'max_output_tokens' : 'max_tokens', now = body[key];
      if (now is int && now < _maxTokensCap) r = await _send(path, {...body, key: (now * 2).clamp(now, _maxTokensCap)}, ep);
    }
    return identical(r.raw, _noToolUse) || identical(r.raw, _truncated) ? (error: ProviderErrorKind.badResponse, raw: null) : r;
  }

  /// 不用工具、不用 response_format 时：把结构写进提示词，让它直接写 JSON。
  String get _plainPrompt => '$systemPrompt\n\nJSON Schema:\n${jsonEncode(jsonSchema)}\n只输出一个符合该 schema 的 JSON 对象，不要其它文字。';

  int? _retryAfter;

  /// 结构化参数被拒（unavailable / badRequest）时，去掉结构化参数、把 schema 写进提示词再发一次；不递归。
  Future<ModelReply> requestWithFallback(List<Map<String, Object?>> messages) => _route((ep) => _withStructFallback(messages, ep));

  Future<ModelReply> _withStructFallback(List<Map<String, Object?>> messages, ModelEndpoint ep) async {
    final (path, body) = _body(messages, ep);
    final reply = await _sendStructured(path, body, ep);
    if (ep.cfg.format == ApiFormat.messages || !const {ProviderErrorKind.unavailable, ProviderErrorKind.badRequest}.contains(reply.error)) return reply;
    final fallback = Map<String, Object?>.from(body);
    if (ep.cfg.format == ApiFormat.chat) {
      fallback.remove('response_format');
      fallback['messages'] = [{'role': 'system', 'content': _plainPrompt}, ...messages];
    } else {
      fallback.remove('text');
      fallback['instructions'] = _plainPrompt;
    }
    return _send(path, fallback, ep); // 不递归；第二次的错误直接交给队列。
  }

  /// 都不发 temperature（2026-12-15）：新一代模型（Claude 5.5 / Fable、OpenAI 推理模型）不收非默认值，中转收到后行为不定。
  (String, Map<String, Object?>) _body(List<Map<String, Object?>> messages, ModelEndpoint ep) {
    final schema = {'name': schemaName, 'strict': true, 'schema': jsonSchema}, cfg = ep.cfg;
    return switch (cfg.format) {
      ApiFormat.chat => ('chat/completions', {'model': cfg.model, 'max_tokens': maxTokens,
          if (reasoningEffort != null) 'reasoning_effort': reasoningEffort,
          'messages': [{'role': 'system', 'content': systemPrompt}, ...messages],
          'response_format': {'type': 'json_schema', 'json_schema': schema}}),
      ApiFormat.responses => ('responses', {'model': cfg.model, 'max_output_tokens': maxTokens,
          'instructions': systemPrompt, 'input': messages, 'text': {'format': {'type': 'json_schema', ...schema}}}),
      ApiFormat.messages => ('messages', {'model': cfg.model, 'max_tokens': maxTokens < _messagesMinTokens ? _messagesMinTokens : maxTokens,
          'system': '$systemPrompt\n\n$_toolInstruction', 'messages': messages,
          'tools': [{'name': _tool, 'description': '提交结构化结果', 'input_schema': _strictSchema(jsonSchema), 'strict': true}],
          'tool_choice': {'type': 'auto'}}),
    };
  }

  Future<ModelReply> _send(String path, Map<String, Object?> body, ModelEndpoint ep) async {
    await beforeRequest?.call();
    final cfg = ep.cfg, uri = _endpoint(cfg, path);
    // 抽取一次要十几到几十秒（gpt-oss-120b 实测 p50 18 s、最长 28.5 s），30 s 的默认上限会把正常请求判成超时
    _live
      ..model = cfg.model
      ..backup = ep.service != 'main';
    liveCalls.phase(_live, LivePhase.waiting);
    final r = await modelRoute.slot(uri.host, () => _post(uri, body, ep));
    if (r.status == 429) {
      _retryAfter = r.retryAfterSec;
      modelRoute.throttled(uri.host);
    }
    final reply = _parse(r, cfg);
    _live.error = reply.error;
    final usage = r.body is Map ? (r.body as Map)['usage'] : null;
    int? n(Object? v) => v is int ? v : null;
    modelAttemptListener?.call((service: ep.service, baseUrl: cfg.baseUrl, model: cfg.model, status: r.status, error: reply.error, ms: r.elapsed.inMilliseconds,
        inputTokens: usage is Map ? n(usage['input_tokens'] ?? usage['prompt_tokens']) : null,
        outputTokens: usage is Map ? n(usage['output_tokens'] ?? usage['completion_tokens']) : null));
    return reply;
  }

  /// 真正发出去的一次：能边写边收就边写边收（docs/progress-plan.md §2）；服务不肯（400）就一次收完，这次运行里记住。
  Future<HttpOutcome> _post(Uri uri, Map<String, Object?> body, ModelEndpoint ep) async {
    final cfg = ep.cfg, bearer = _bearer(cfg, ep.key), headers = _headers(cfg, ep.key);
    void sent() {
      _live
        ..tries += 1
        ..chars = 0
        ..lastMs = 0;
      liveCalls.phase(_live, LivePhase.sent);
    }

    sent();
    if (http.streaming && !_noStream.contains(uri)) {
      Future<HttpOutcome> stream() => http.postStream(uri, bearer, {...body, 'stream': true, if (cfg.format == ApiFormat.chat) 'stream_options': {'include_usage': true}},
              headers: headers, total: timeout, onPiece: ({required int chars, required bool thinking}) {
            _live
              ..chars += chars
              ..lastMs = DateTime.now().millisecondsSinceEpoch;
            liveCalls.phase(_live, thinking && _live.chars == 0 ? LivePhase.thinking : LivePhase.writing);
          });
      var r = await stream();
      if (r.status == null && r.body is Map && (r.body as Map)['_transport'] == 'frozen') {
        sent();
        r = await stream(); // App 在后台被系统冻住过：不是服务的问题，马上重发一次
      }
      if (r.status != 400) return r;
      sent();
      final plain = await http.postJson(uri, bearer, body, headers: headers, total: timeout);
      if (plain.status == 200) _noStream.add(uri);
      return plain;
    }
    return http.postJson(uri, bearer, body, headers: headers, total: timeout);
  }

  static final _noStream = <Uri>{};

  ModelReply _parse(HttpOutcome r, ModelConfig cfg) {
    if (r.status == null) return (error: r.transport ?? ProviderErrorKind.network, raw: null);
    if (cfg.format == ApiFormat.chat && r.status == 200 && _chatTruncated(r.body)) return (error: ProviderErrorKind.badResponse, raw: _truncated);
    final error = cfg.format == ApiFormat.chat ? classifyChat(r.status!, r.body) : classifyModelHttp(r.status!, r.body);
    if (error != null) return (error: error, raw: null);
    final data = r.body as Map;
    if (cfg.format != ApiFormat.chat && (data['error'] != null || data['status'] == 'failed')) return (error: ProviderErrorKind.unavailable, raw: null);
    try {
      switch (cfg.format) {
        case ApiFormat.chat:
          return (error: null, raw: decodeStringified(_jsonObject((((data['choices'] as List).first as Map)['message'] as Map)['content'] as String)));
        case ApiFormat.responses:
          if (data['status'] == 'incomplete') return (error: ProviderErrorKind.badResponse, raw: _truncated);
          final out = StringBuffer();
          for (final item in data['output'] as List) {
            if ((item as Map)['type'] != 'message') continue;
            for (final part in item['content'] as List) {
              if ((part as Map)['type'] == 'output_text') out.write(part['text'] as String);
            }
          }
          return (error: null, raw: decodeStringified(_jsonObject(out.toString())));
        case ApiFormat.messages:
          if (data['stop_reason'] == 'max_tokens') return (error: ProviderErrorKind.badResponse, raw: _truncated);
          final text = StringBuffer();
          for (final part in data['content'] as List) {
            if ((part as Map)['type'] == 'tool_use' && part['input'] is Map) return (error: null, raw: _unwrapped(decodeStringified(part['input'])));
            if (part['type'] == 'text' && part['text'] is String) text.write(part['text']);
          }
          // 没遵守强制工具调用：文字里有 JSON 对象就用它（照样经调用方的 schema 与业务校验），没有就让 [_sendStructured] 重发
          Object? fromText;
          try {
            fromText = _jsonObject(text.toString());
          } on FormatException {
            fromText = null;
          }
          return fromText is Map ? (error: null, raw: decodeStringified(fromText)) : (error: ProviderErrorKind.badResponse, raw: _noToolUse);
      }
    } on FormatException {
      return (error: ProviderErrorKind.badResponse, raw: null);
    } on TypeError {
      return (error: ProviderErrorKind.badResponse, raw: null);
    }
  }
}

/// Chat 格式的回复被输出上限截断：报了 length；或者正文为空却已经产出了 token（2026-12-15 实测 deepseek-v4.1-flash · high
/// 推理耗光上限时这样回，还报 stop）。一个 token 都没有的空回复不算（多半是服务静默拦掉的，加大上限没用）。
bool _chatTruncated(Object? body) {
  final choices = body is Map ? body['choices'] : null;
  if (choices is! List || choices.isEmpty || choices.first is! Map) return false;
  final choice = choices.first as Map, message = choice['message'], content = message is Map ? message['content'] : null;
  final used = (body as Map)['usage'] is Map ? (body['usage'] as Map)['completion_tokens'] : null;
  return choice['finish_reason'] == 'length' || ((content == null || '$content'.trim().isEmpty) && used is int && used > 0);
}

/// 取第一个完整 JSON 对象；围栏、前后说明被跳过，字符串内的括号与转义不参与计数。
Object? _jsonObject(String text) {
  var start = -1, depth = 0, quoted = false, escaped = false;
  for (var i = 0; i < text.length; i++) {
    final ch = text[i];
    if (start < 0) {
      if (ch == '{') { start = i; depth = 1; }
      continue;
    }
    if (escaped) { escaped = false; continue; }
    if (quoted && ch == r'\') { escaped = true; continue; }
    if (ch == '"') { quoted = !quoted; continue; }
    if (quoted) continue;
    if (ch == '{') depth++;
    if (ch == '}' && --depth == 0) return jsonDecode(text.substring(start, i + 1));
  }
  throw const FormatException('No complete JSON object');
}

class ModelServiceException implements Exception {
  const ModelServiceException(this.kind);
  final ProviderErrorKind kind;
  @override
  String toString() => 'ModelServiceException(${kind.name})';
}

/// 设置页“测试连接”：只取模型列表，不发抽取请求。失败通过 kind 交给界面提示。
/// 设置页"测试连接"（用户 2026-12-13：模型有回复才算没问题，光能拉到模型列表不算）：
/// 用和后台任务一样的结构化调用（同样的地址、格式、工具调用 / json_schema）让模型交一个小 JSON，交对了才算通过。
Future<({ProviderErrorKind? error, Duration took})> testModel(ModelHttp http, ModelConfig cfg, String key) async {
  final sw = Stopwatch()..start();
  final r = await ModelCall(http, cfg,
      key: key,
      systemPrompt: '这是连接测试。按要求提交结果：ok 填 true。',
      jsonSchema: const {'type': 'object', 'properties': {'ok': {'type': 'boolean'}}, 'required': ['ok'], 'additionalProperties': false},
      schemaName: 'connection_test',
      maxTokens: 1024, // 带思考的模型先想一会儿，太小会被截断（Messages 格式另有下限）
      timeout: const Duration(seconds: 60)).request([{'role': 'user', 'content': '连接测试：请提交 ok = true。'}]);
  final answered = r.error == null && r.raw is Map && (r.raw as Map)['ok'] == true;
  return (error: r.error ?? (answered ? null : ProviderErrorKind.badResponse), took: sw.elapsed);
}

Future<List<String>> listModels(ModelHttp http, ModelConfig cfg, String key) async {
  final HttpOutcome r;
  try {
    r = await http.getJson(_endpoint(cfg, 'models'), _bearer(cfg, key), headers: _headers(cfg, key));
  } on FormatException {
    throw const ModelServiceException(ProviderErrorKind.badRequest);
  } on ArgumentError {
    throw const ModelServiceException(ProviderErrorKind.badRequest);
  }
  if (r.status == null) throw ModelServiceException(r.transport ?? ProviderErrorKind.network);
  final error = classifyModelHttp(r.status!, r.body);
  if (error != null) throw ModelServiceException(error);
  final data = r.body as Map;
  if (data['error'] != null) throw const ModelServiceException(ProviderErrorKind.unavailable);
  if (data['data'] is! List) throw const ModelServiceException(ProviderErrorKind.badResponse);
  final models = <String>[];
  for (final row in data['data'] as List) {
    if (row is! Map || row['id'] is! String || (row['id'] as String).isEmpty) throw const ModelServiceException(ProviderErrorKind.badResponse);
    models.add(row['id'] as String);
  }
  return models;
}
