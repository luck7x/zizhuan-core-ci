// 错误信封分类（02 §3.4、06 §8.4；与 lab/model-contract/gemini_contract.py 的 classify 一致）。
import 'dart:convert';

/// [modelUnavailable]：服务说这个模型没有可用的提供商 / 不存在（模型下线或名字写错）。仍按暂时的错误退避重试（也可能是一时没有提供商），
/// 但界面要明确说"换个模型"（2026-12-12：中转下线 claude-haiku-4-5-20251001 后返回 503 overloaded_error，App 只当成"暂时不可用"一直静默重试）。
enum ProviderErrorKind { auth, paymentRequired, blockedUserAgent, rateLimited, unavailable, modelUnavailable, timeout, network, badRequest, badResponse, schemaViolation }

/// 服务返回的错误里说的是"这个模型用不了"：new-api / one-api 等中转、OpenAI、Anthropic 常见的几种说法。
final _modelGone = RegExp(r'没有可用提供商支持模型|无可用渠道|model[ _-]?not[ _-]?found|model\b[^.]{0,80}does not exist|no available (channel|provider)', caseSensitive: false);

/// 一时性的说法（"无可用渠道，正在冷却""稍后再试"）：不算模型用不了（晴耕雨读评审 R12 发现的误判，2026-12-13 跟改）。
final _temporary = RegExp(r'冷却|稍后|暂时|cooldown|temporar|try again|retry', caseSensitive: false);

bool _saysModelGone(Object? body) {
  if (body is! Map) return false;
  final e = body['error'];
  if (e is Map && '${e['code'] ?? ''}'.contains('model_not_found')) return true;
  final m = e is Map ? e['message'] : e ?? body['message'];
  return m is String && _modelGone.hasMatch(m) && !_temporary.hasMatch(m);
}

/// 共用 HTTP 状态和 JSON 外壳分类；成功时仍需检查各格式的结果字段。
ProviderErrorKind? classifyModelHttp(int status, Object? body) {
  if (status == 401 || status == 403) return jsonEncode(body).contains('1010') ? ProviderErrorKind.blockedUserAgent : ProviderErrorKind.auth;
  if (status == 402) return ProviderErrorKind.paymentRequired;
  if (status == 429) return ProviderErrorKind.rateLimited;
  if (status != 200 && _saysModelGone(body)) return ProviderErrorKind.modelUnavailable;
  if (status >= 500) return ProviderErrorKind.unavailable;
  if (status != 200) return ProviderErrorKind.badRequest;
  if (body is! Map || body.containsKey('_nonjson')) return ProviderErrorKind.badResponse;
  if (body['error'] != null) return _saysModelGone(body) ? ProviderErrorKind.modelUnavailable : ProviderErrorKind.unavailable;
  return null;
}

/// OpenAI 兼容 Chat 信封。HTTP 200 + error 仍按上游不可用处理。
ProviderErrorKind? classifyChat(int status, Object? body) {
  final error = classifyModelHttp(status, body);
  if (error != null) return error;
  final data = body as Map;
  if (data.containsKey('error')) return _saysModelGone(data) ? ProviderErrorKind.modelUnavailable : ProviderErrorKind.unavailable;
  final ch = data['choices'];
  if (ch is! List || ch.isEmpty || ch.first is! Map) return ProviderErrorKind.badResponse;
  final msg = (ch.first as Map)['message'];
  if (msg is! Map || msg['content'] is! String) return ProviderErrorKind.badResponse;
  if ((ch.first as Map)['finish_reason'] == 'length') return ProviderErrorKind.badResponse;
  return null;
}

/// Cloudflare Workers AI：{success, errors, result}。
ProviderErrorKind? classifyCloudflare(int status, Object? body) {
  if (status == 401 || status == 403) return ProviderErrorKind.auth;
  if (status == 429) return ProviderErrorKind.rateLimited;
  if (status >= 500) return ProviderErrorKind.unavailable;
  if (status != 200) return ProviderErrorKind.badRequest;
  if (body is! Map || body['success'] != true || (body['errors'] is List && (body['errors'] as List).isNotEmpty)) return ProviderErrorKind.badResponse;
  if (body['result'] == null) return ProviderErrorKind.badResponse;
  return null;
}
