// 模型调用的路由（docs/ai-service-plan.md §2–§4）：三类任务的候选链怎么拼；主模型彻底失败换备用模型、再换备用服务；
// 主服务认证失败跳过主服务其余候选；只有主服务的认证类错误才交出去让调用方暂停；短熔断；429 按 Retry-After 原地等一次；
// 每次实际请求都交给记录者；api_calls 的统计。
import 'package:drift/native.dart';
import 'package:test/test.dart';
import 'package:zizhuan_core/assembly/assembly.dart';
import 'package:zizhuan_core/base/src/clock.dart';
import 'package:zizhuan_core/infra/src/ai/clients.dart';
import 'package:zizhuan_core/infra/src/ai/envelope.dart';
import 'package:zizhuan_core/infra/src/ai/model_call.dart';
import 'package:zizhuan_core/infra/src/ai/model_config.dart';
import 'package:zizhuan_core/infra/src/ai/model_roles.dart';
import 'package:zizhuan_core/infra/src/ai/model_route.dart';
import 'package:zizhuan_core/infra/src/jobs/api_calls.dart';

class FakeHttp extends ModelHttp {
  final replies = <String, List<HttpOutcome>>{}; // "地址主机|模型" → 依次的回复；用完后重复最后一个
  final calls = <String>[];

  @override
  Future<HttpOutcome> postJson(Uri uri, String bearer, Object body,
      {Duration total = const Duration(seconds: 30), Map<String, String> headers = const {}}) async {
    final k = '${uri.host}|${(body as Map)['model']}';
    calls.add(k);
    final q = replies[k] ?? [ok];
    return q.length == 1 ? q.single : q.removeAt(0);
  }
}

final ok = HttpOutcome(200, {'stop_reason': 'tool_use', 'content': [{'type': 'tool_use', 'name': 'submit_extraction', 'input': {'ok': true}}],
  'usage': {'input_tokens': 10, 'output_tokens': 3}}, const Duration(milliseconds: 1200));
HttpOutcome status(int s) => HttpOutcome(s, {'error': 'x'}, Duration.zero);

void main() {
  late FakeHttp http;
  final attempts = <ModelAttempt>[];
  setUp(() {
    http = FakeHttp();
    resetModelRoute();
    attempts.clear();
    modelAttemptListener = attempts.add;
  });
  tearDown(() => modelAttemptListener = null);

  const main = ModelConfig(baseUrl: 'https://main.example/v1', format: ApiFormat.messages, model: 'm-daily');
  const backup = BackupService(baseUrl: 'https://backup.example/v1', format: ApiFormat.messages, models: {ModelRole.portrait: 'b-portrait'});
  const roles = AiRoles(daily: RoleModels(backup: 'm-daily-2'), portrait: RoleModels(model: 'm-portrait', backup: 'm-portrait-2'));

  group('候选链', () {
    String show(List<ModelEndpoint> l) => [for (final e in l) '${e.service}:${e.cfg.model}'].join(' ');
    test('日常：主服务备用模型 → 备用服务同名；整理一天没单独填 = 和日常相同（连备用也是）；画像用自己的；没有备用服务密钥就不排它', () {
      expect(primaryModel(ModelRole.daily, main, roles), 'm-daily');
      expect(show(fallbacksFor(ModelRole.daily, main, 'k', roles, backup: backup, backupKey: 'bk')), 'main:m-daily-2 backup:m-daily');
      expect(primaryModel(ModelRole.day, main, roles), 'm-daily');
      expect(show(fallbacksFor(ModelRole.day, main, 'k', roles, backup: backup, backupKey: 'bk')), 'main:m-daily-2 backup:m-daily');
      expect(primaryModel(ModelRole.portrait, main, roles), 'm-portrait');
      expect(show(fallbacksFor(ModelRole.portrait, main, 'k', roles, backup: backup, backupKey: 'bk')), 'main:m-portrait-2 backup:b-portrait');
      expect(show(fallbacksFor(ModelRole.portrait, main, 'k', roles, backup: backup)), 'main:m-portrait-2');
      expect(fallbacksFor(ModelRole.daily, main, 'k', const AiRoles(daily: RoleModels(backup: 'm-daily'))), isEmpty, reason: '备用和主模型相同就不排');
    });

    test('设置的读写：缺字段、乱写都按默认', () {
      expect(AiRoles.fromJson(roles.toJson()).portrait.backup, 'm-portrait-2');
      expect(AiRoles.fromJson('坏的').day.model, '');
      final b = BackupService.fromJson(backup.toJson())!;
      expect([b.baseUrl, b.format, b.models[ModelRole.portrait], b.models[ModelRole.daily]], ['https://backup.example/v1', ApiFormat.messages, 'b-portrait', null]);
      expect(BackupService.fromJson({'baseUrl': ''}), isNull);
    });
  });

  ModelCall call(List<ModelEndpoint> fallbacks) => ModelCall(http, main,
      key: 'k', systemPrompt: 'p', jsonSchema: const {'type': 'object'}, schemaName: 's', fallbacks: fallbacks,
      noToolUseWaits: const [Duration.zero, Duration.zero, Duration.zero], maxRateLimitWait: Duration.zero);
  final chain = fallbacksFor(ModelRole.daily, main, 'k', roles, backup: backup, backupKey: 'bk');
  final msgs = [{'role': 'user', 'content': 'x'}];

  test('主模型 502（当场重发用完）→ 换主服务备用模型；之后 60 秒内先跳过主模型；只有一个候选时不熔断', () async {
    http.replies['main.example|m-daily'] = [status(502)];
    final r = await call(chain).request(msgs);
    expect(r.raw, {'ok': true});
    expect(http.calls, ['main.example|m-daily', 'main.example|m-daily', 'main.example|m-daily', 'main.example|m-daily', 'main.example|m-daily-2']);
    http.calls.clear();
    await call(chain).request(msgs);
    expect(http.calls, ['main.example|m-daily-2'], reason: '熔断中，先跳过');
    resetModelRoute();
    http.calls.clear();
    http.replies.clear();
    await call(const []).request(msgs);
    expect(http.calls, ['main.example|m-daily']);
  });

  test('主服务认证失败：跳过主服务其余候选、直接用备用服务；全失败时交出主服务的认证错误（调用方据此暂停）', () async {
    http.replies['main.example|m-daily'] = [status(401)];
    var r = await call(chain).request(msgs);
    expect(r.raw, {'ok': true});
    expect(http.calls, ['main.example|m-daily', 'backup.example|m-daily']);
    resetModelRoute();
    http.calls.clear();
    http.replies['backup.example|m-daily'] = [status(503)];
    r = await call(chain).request(msgs);
    expect(r.error, ProviderErrorKind.auth);
  });

  test('只有备用服务认证失败：不让主服务暂停，按服务不可用交出', () async {
    http.replies['main.example|m-daily'] = [status(502)];
    http.replies['main.example|m-daily-2'] = [status(502)];
    http.replies['backup.example|m-daily'] = [status(401)];
    final r = await call(chain).request(msgs);
    expect(r.error, ProviderErrorKind.unavailable);
  });

  test('429：按 Retry-After 原地等一次再试；每次实际请求都交给记录者（服务、模型、状态、耗时、token）', () async {
    final limited = status(429)..retryAfterSec = 3;
    http.replies['main.example|m-daily'] = [limited, ok];
    final r = await call(const []).request(msgs);
    expect(r.raw, {'ok': true});
    expect([for (final a in attempts) '${a.service}|${a.model}|${a.status}|${a.error?.name}'],
        ['main|m-daily|429|rateLimited', 'main|m-daily|200|null']);
    expect([attempts.last.ms, attempts.last.inputTokens, attempts.last.outputTokens], [1200, 10, 3]);
  });

  test('api_calls：记录与最近 24 小时的统计（成功率、成功请求的中位耗时、最近一次失败）', () async {
    final db = assembledDb(NativeDatabase.memory());
    final clock = FakeClock(DateTime.utc(2026, 12, 15).millisecondsSinceEpoch);
    final s = assembledStore(db, clock);
    try {
      await recordApiCall(s, service: 'main', model: 'm', status: 200, ms: 1000);
      await recordApiCall(s, service: 'main', model: 'm', status: 200, ms: 3000);
      await recordApiCall(s, service: 'main', model: 'm', status: 502, error: 'unavailable', ms: 100);
      await recordApiCall(s, service: 'backup', model: 'b', status: 200, ms: 2000);
      final st = {for (final x in await apiCallStats(s)) '${x.service}|${x.model}': x};
      expect([st['main|m']!.calls, st['main|m']!.ok, st['main|m']!.medianMs, st['main|m']!.lastError], [3, 2, 3000, 'unavailable']);
      expect(st['backup|b']!.rate, 1);
      clock.advance(const Duration(days: 8));
      await pruneApiCalls(s);
      expect(await apiCallStats(s), isEmpty);
    } finally {
      await db.close();
    }
  });
}
