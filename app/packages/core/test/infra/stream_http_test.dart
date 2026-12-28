// 边写边收与断网（docs/progress-plan.md §2、§3）：本机起一个假服务，走真的客户端。三种格式拼回来和一次收完一样；中途断开、一直没动静、
// 不肯流式的服务；断了停下、通了接着做。
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:drift/native.dart';
import 'package:test/test.dart';
import 'package:zizhuan_core/assembly/activity.dart';
import 'package:zizhuan_core/assembly/assembly.dart';
import 'package:zizhuan_core/base/src/clock.dart';
import 'package:zizhuan_core/base/src/ids.dart';
import 'package:zizhuan_core/infra/src/ai/clients.dart';
import 'package:zizhuan_core/infra/src/ai/envelope.dart';
import 'package:zizhuan_core/infra/src/ai/live_calls.dart';
import 'package:zizhuan_core/infra/src/ai/model_call.dart';
import 'package:zizhuan_core/infra/src/ai/model_config.dart';
import 'package:zizhuan_core/infra/src/ai/model_route.dart';
import 'package:zizhuan_core/infra/src/ai/net_watch.dart';
import 'package:zizhuan_core/infra/src/jobs/job_queue.dart';
import 'package:zizhuan_core/infra/src/jobs/service_pause.dart';

/// 假装连不上的客户端：真的请求照发，探测一律不通。
class Unreachable extends ModelHttp {
  Unreachable() : super(streaming: true);
  int probes = 0;
  @override
  Future<bool> reach(Uri uri) async {
    probes++;
    return false;
  }
}

void main() {
  late HttpServer server;
  late Future<void> Function(HttpRequest r, Map body) answer;
  final bodies = <Map>[];

  setUp(() async {
    resetModelRoute();
    bodies.clear();
    server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    server.listen((r) async {
      final text = await utf8.decodeStream(r), body = text.isEmpty ? const {} : jsonDecode(text) as Map;
      if (r.method == 'POST') bodies.add(body);
      await answer(r, body);
    });
  });
  tearDown(() => server.close(force: true));

  ModelCall call(ApiFormat format, {ModelHttp? http, Duration timeout = const Duration(seconds: 20)}) => ModelCall(http ?? ModelHttp(streaming: true),
      ModelConfig(baseUrl: 'http://127.0.0.1:${server.port}/${format.name}', format: format, model: 'm'),
      key: 'k', systemPrompt: 's', jsonSchema: const {'type': 'object'}, schemaName: 'person_portrait_v3', noToolUseWaits: const [], timeout: timeout);
  Future<ModelReply> ask(ModelCall c) => c.request([{'role': 'user', 'content': 'x'}]);
  Future<void> sse(HttpRequest r, List<Object> events, {bool close = true, Duration gap = Duration.zero}) async {
    r.response.headers.contentType = ContentType('text', 'event-stream', charset: 'utf-8');
    r.response.bufferOutput = false;
    for (final e in events) {
      r.response.write('data: ${e is String ? e : jsonEncode(e)}\n\n');
      await r.response.flush();
      if (gap > Duration.zero) await Future<void>.delayed(gap);
    }
    if (close) await r.response.close();
  }

  Map delta(String text, {String? finish, String? think}) => {'choices': [{'delta': {'content': ?(text.isEmpty ? null : text), 'reasoning_content': ?think}, 'finish_reason': finish}]};

  test('Chat：一块块拼回整段；想的和写的分开说，收到多少字看得到；用量也记上', () async {
    answer = (r, _) => sse(r, [delta('', think: '嗯'), delta('{"a":'), delta('"你好"}'), delta('', finish: 'stop'), {'choices': <Object>[], 'usage': {'prompt_tokens': 7, 'completion_tokens': 3}}, '[DONE]'],
        gap: const Duration(milliseconds: 40));
    final phases = <String>[], attempts = <ModelAttempt>[];
    modelAttemptListener = attempts.add;
    addTearDown(() => modelAttemptListener = null);
    final sub = liveCalls.changes.listen((_) => phases.addAll([for (final c in liveCalls.now) '${c.task} ${c.phase.name}']));
    final done = ask(call(ApiFormat.chat));
    // 还没写完就看得到收了多少字（机器忙时多等一会儿）
    var seen = 0;
    for (var i = 0; i < 200 && seen == 0 && liveCalls.now.isNotEmpty; i++) {
      seen = liveCalls.now.single.chars;
      await Future<void>.delayed(const Duration(milliseconds: 5));
    }
    expect(seen, greaterThan(0));
    expect((await done).raw, {'a': '你好'});
    await sub.cancel();
    expect(phases, ['person_portrait waiting', 'person_portrait sent', 'person_portrait thinking', 'person_portrait writing']);
    expect(liveCalls.now, isEmpty);
    expect((attempts.single.inputTokens, attempts.single.outputTokens), (7, 3));
    expect(bodies.single['stream'], isTrue);
  });

  test('Messages：工具参数、纯文字、被截断；Responses：最后一条带着整段', () async {
    List<Object> tool(List<String> parts, String stop) => [
          {'type': 'message_start', 'message': {'usage': {'input_tokens': 5}}},
          {'type': 'content_block_start', 'index': 0, 'content_block': {'type': 'tool_use', 'name': 'submit_extraction', 'input': <String, Object>{}}},
          for (final p in parts) {'type': 'content_block_delta', 'index': 0, 'delta': {'type': 'input_json_delta', 'partial_json': p}},
          {'type': 'content_block_stop', 'index': 0},
          {'type': 'message_delta', 'delta': {'stop_reason': stop}, 'usage': {'output_tokens': 2}},
          {'type': 'message_stop'},
        ];
    answer = (r, _) => sse(r, tool(['{"a"', ':1}'], 'tool_use'));
    expect((await ask(call(ApiFormat.messages))).raw, {'a': 1});
    answer = (r, _) => sse(r, [
          {'type': 'message_start', 'message': <String, Object>{}},
          {'type': 'content_block_start', 'index': 0, 'content_block': {'type': 'text', 'text': ''}},
          {'type': 'content_block_delta', 'index': 0, 'delta': {'type': 'text_delta', 'text': '好的：{"b":2}'}},
          {'type': 'message_stop'},
        ]);
    expect((await ask(call(ApiFormat.messages))).raw, {'b': 2});
    answer = (r, _) => sse(r, [
          {'type': 'response.output_text.delta', 'delta': '{"c":3}'},
          {'type': 'response.completed', 'response': {'status': 'completed', 'output': [{'type': 'message', 'content': [{'type': 'output_text', 'text': '{"c":3}'}]}]}},
        ]);
    expect((await ask(call(ApiFormat.responses))).raw, {'c': 3});
  });

  test('写到一半断开：算网络断了，不把半截当结果；服务在中途报错：算服务不可用', () async {
    answer = (r, _) => sse(r, [delta('{"a":')]);
    expect((await ask(call(ApiFormat.chat))).error, ProviderErrorKind.network);
    answer = (r, _) => sse(r, [delta('{"a":'), {'error': {'message': 'overloaded'}}]);
    expect((await ask(call(ApiFormat.chat))).error, ProviderErrorKind.unavailable);
  });

  test('不肯流式的服务：回 400 就一次收完，之后不再试；忽略 stream、直接回整段 JSON 的也认', () async {
    final whole = {'choices': [{'message': {'content': '{"a":1}'}, 'finish_reason': 'stop'}]};
    Future<void> json(HttpRequest r, int status, Object body) async {
      r.response
        ..statusCode = status
        ..headers.contentType = ContentType.json
        ..write(jsonEncode(body));
      await r.response.close();
    }

    answer = (r, _) => json(r, 200, whole);
    expect((await ask(call(ApiFormat.chat))).raw, {'a': 1});
    answer = (r, body) => body['stream'] == true ? json(r, 400, {'error': {'message': 'stream not supported'}}) : json(r, 200, whole);
    expect((await ask(call(ApiFormat.chat))).raw, {'a': 1});
    bodies.clear();
    expect((await ask(call(ApiFormat.chat))).raw, {'a': 1});
    expect(bodies.single.containsKey('stream'), isFalse);
  });

  test('一直没动静又连不上：很快就断开，不等到超时；只是慢、连得上的照样等', () async {
    final hold = Completer<void>();
    answer = (r, _) => r.method == 'GET' ? r.response.close() : hold.future.then((_) => sse(r, [delta('{"a":1}', finish: 'stop')]));
    final dead = Unreachable(), sw = Stopwatch()..start();
    final uri = Uri.parse('http://127.0.0.1:${server.port}/x');
    final r = await dead.postStream(uri, '', const {}, onPiece: ({required int chars, required bool thinking}) {}, quiet: const Duration(milliseconds: 300));
    expect((r.status, r.transport), (null, ProviderErrorKind.network));
    expect(dead.probes, 2);
    expect(sw.elapsed, lessThan(const Duration(seconds: 3)));
    final slow = ModelHttp(streaming: true).postStream(uri, '', const {}, onPiece: ({required int chars, required bool thinking}) {}, quiet: const Duration(milliseconds: 200));
    await Future<void>.delayed(const Duration(milliseconds: 900));
    hold.complete();
    expect((await slow).status, 200);
  });

  test('断网：一试就通的不算；真断了一直试到通，通了叫一声', () async {
    var up = true, back = 0;
    final net = NetWatch(reach: () async => up, onBack: () async => back++, waits: const [Duration(milliseconds: 30)]);
    addTearDown(net.close);
    net.suspect();
    await Future<void>.delayed(const Duration(milliseconds: 20));
    expect((net.lost, back), (false, 0));
    up = false;
    net.suspect();
    await Future<void>.delayed(const Duration(milliseconds: 100));
    expect(net.lost, isTrue);
    expect(net.nextProbeMs, isNotNull);
    up = true;
    await Future<void>.delayed(const Duration(milliseconds: 80));
    expect((net.lost, back), (false, 1));
  });

  test('通了以后：因为断网在等的马上接着做、次数清零，别的原因照旧；正在做什么读得出来', () async {
    final db = assembledDb(NativeDatabase.memory()), clock = FakeClock(1000000), s = assembledStore(db, clock, newId: sequentialIds('j'));
    addTearDown(db.close);
    final q = KindJobQueue(s, kind: 'day_relations');
    for (final (day, error) in const [('2026-12-01', 'network'), ('2026-12-02', 'unavailable')]) {
      await q.enqueue(day, idempotencyKey: day);
      await q.fail((await q.claim())!, error);
    }
    await q.enqueue('2026-12-03', idempotencyKey: 'c');
    await q.claim();
    await q.enqueue('2026-12-04', idempotencyKey: 'd');
    final work = await readAiWork(s);
    expect([for (final w in work) '${w.subject} ${w.state} ${w.attempt} ${w.error}'],
        ['2026-12-03 running 0 null', '2026-12-01 retry 1 network', '2026-12-02 retry 1 unavailable', '2026-12-04 queued 0 null']);
    expect(work.first.startedMs, clock.ms);
    expect(await resumeAfterNetwork(s, modelServiceKinds), 1);
    expect([for (final w in await readAiWork(s)) if (w.state == 'retry') (w.subject, w.nextMs == clock.ms, w.attempt)], [('2026-12-01', true, 0), ('2026-12-02', false, 1)]);
  });
}
