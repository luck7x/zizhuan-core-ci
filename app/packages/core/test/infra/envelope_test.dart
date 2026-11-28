import 'package:test/test.dart';
import 'package:zizhuan_core/infra/src/ai/envelope.dart';

void main() {
  const k = ProviderErrorKind.values;
  Map ok([String? finish]) => {'choices': [{'message': {'content': '{}'}, 'finish_reason': finish ?? 'stop'}]};

  test('OpenAI 兼容信封（model-service）', () {
    final table = <(int, Object?), ProviderErrorKind?>{
      (200, ok()): null,
      (401, {'error': 'bad key'}): ProviderErrorKind.auth,
      (403, {'error': 'error code: 1010'}): ProviderErrorKind.blockedUserAgent,
      (403, {'error': 'forbidden'}): ProviderErrorKind.auth,
      (402, null): ProviderErrorKind.paymentRequired,
      (429, null): ProviderErrorKind.rateLimited,
      (500, null): ProviderErrorKind.unavailable,
      (503, null): ProviderErrorKind.unavailable,
      (400, {'error': 'bad'}): ProviderErrorKind.badRequest,
      (404, null): ProviderErrorKind.badRequest,
      (200, {'_nonjson': '<html>'}): ProviderErrorKind.badResponse,
      (200, [1]): ProviderErrorKind.badResponse,
      (200, {'error': {'message': '没有可用提供商', 'type': 'http_error', 'upstream_status': 503}}): ProviderErrorKind.unavailable,
      (200, {'choices': []}): ProviderErrorKind.badResponse,
      (200, {'choices': [{'message': {'content': null}}]}): ProviderErrorKind.badResponse,
      (200, ok('length')): ProviderErrorKind.badResponse,
    };
    table.forEach((input, want) => expect(classifyChat(input.$1, input.$2), want, reason: '$input'));
    expect(k, contains(ProviderErrorKind.schemaViolation)); // 由 classifyV3 的致命错误给出
  });

  test('Cloudflare 信封', () {
    expect(classifyCloudflare(200, {'success': true, 'errors': [], 'result': {'answers': {}}}), isNull);
    expect(classifyCloudflare(200, {'success': false, 'errors': [{'code': 5006}], 'result': null}), ProviderErrorKind.badResponse);
    expect(classifyCloudflare(200, {'success': true, 'errors': [], 'result': null}), ProviderErrorKind.badResponse);
    expect(classifyCloudflare(403, {}), ProviderErrorKind.auth);
    expect(classifyCloudflare(429, {}), ProviderErrorKind.rateLimited);
    expect(classifyCloudflare(502, {}), ProviderErrorKind.unavailable);
    expect(classifyCloudflare(400, {}), ProviderErrorKind.badRequest);
  });
}
