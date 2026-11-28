// 错误信封分类（02 §3.4、06 §8.4；与 lab/model-contract/gemini_contract.py 的 classify 一致）。
import 'dart:convert';

enum ProviderErrorKind { auth, paymentRequired, blockedUserAgent, rateLimited, unavailable, timeout, network, badRequest, badResponse, schemaViolation }

/// 共用 HTTP 状态和 JSON 外壳分类；成功时仍需检查各格式的结果字段。
ProviderErrorKind? classifyModelHttp(int status, Object? body) {
  if (status == 401 || status == 403) return jsonEncode(body).contains('1010') ? ProviderErrorKind.blockedUserAgent : ProviderErrorKind.auth;
  if (status == 402) return ProviderErrorKind.paymentRequired;
  if (status == 429) return ProviderErrorKind.rateLimited;
  if (status >= 500) return ProviderErrorKind.unavailable;
  if (status != 200) return ProviderErrorKind.badRequest;
  if (body is! Map || body.containsKey('_nonjson')) return ProviderErrorKind.badResponse;
  if (body['error'] != null) return ProviderErrorKind.unavailable;
  return null;
}

/// OpenAI 兼容 Chat 信封。HTTP 200 + error 仍按上游不可用处理。
ProviderErrorKind? classifyChat(int status, Object? body) {
  final error = classifyModelHttp(status, body);
  if (error != null) return error;
  final data = body as Map;
  if (data.containsKey('error')) return ProviderErrorKind.unavailable;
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
