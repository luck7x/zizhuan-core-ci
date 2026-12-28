// 三个模型服务的最小客户端（dart:io HttpClient：标准库、可设超时、可中止，不另加依赖）。
// 重试只由任务队列负责（06 §8.4），这里不重试、不跟随重定向。
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'envelope.dart';
import 'stream_reply.dart';

class HttpOutcome {
  HttpOutcome(this.status, this.body, this.elapsed, [this.transport]);
  final int? status; // null = 超时或网络错误
  final Object? body;
  final Duration elapsed;
  final ProviderErrorKind? transport;
  int? retryAfterSec; // 429 时服务器给的 Retry-After（秒）；没给为空
}

/// 设置页"代理"（settings.value_json = "http://地址:端口" 或 "socks5://地址:端口"）：所有模型请求（识别、全天整理、Cloudflare）都走它；没有就直连。
const proxySetting = 'network_proxy';

/// 设置页填的代理：空 → ''（直连）；只填端口 → 本机 127.0.0.1（手机上的 Clash 等）；"地址:端口"原样；
/// 类型按 [socks]，填的内容带 http:// / socks5:// 时以它为准；填得不对 → null。
String? normalizeProxy(String input, {bool socks = false}) {
  var s = input.trim().replaceFirst(RegExp(r'/$'), '');
  final scheme = RegExp(r'^(https?|socks5?)://', caseSensitive: false).firstMatch(s);
  if (scheme != null) {
    socks = scheme[1]!.toLowerCase().startsWith('socks');
    s = s.substring(scheme.end);
  }
  if (s.isEmpty) return '';
  final m = RegExp(r'^(?:([A-Za-z0-9.-]+):)?(\d{1,5})$').firstMatch(s);
  final port = m == null ? 0 : int.parse(m[2]!);
  return port < 1 || port > 65535 ? null : '${socks ? 'socks5' : 'http'}://${m![1] ?? '127.0.0.1'}:$port';
}

HttpClient _client(String? proxy) {
  final c = HttpClient()
    ..connectionTimeout = const Duration(seconds: 10) // SOCKS 握手 + TLS 也算在内
    // 空闲连接只留 4 秒（默认 15 秒）：中转服务常在几秒后关掉空闲连接，复用到已断的连接会让下一次请求立刻失败
    // （晴耕雨读 2026-12-12 真机上发现：测试连接通、接着发消息"连不上"；两个项目用同一份客户端）
    ..idleTimeout = const Duration(seconds: 4);
  final p = proxy == null ? null : Uri.parse(proxy);
  if (p == null) {
    c.findProxy = HttpClient.findProxyFromEnvironment;
  } else if (p.scheme == 'socks5') {
    c
      ..findProxy = ((_) => 'DIRECT')
      ..connectionFactory = (uri, _, _) => _socks5(p.host, p.port, uri);
  } else {
    c.findProxy = (_) => 'PROXY ${p.host}:${p.port}';
  }
  return c;
}

/// 经 SOCKS5 代理（不带认证；域名交给代理解析）连到 [target]，再在隧道里做 TLS。
/// lean: 只支持 https 目标——握手时已经监听了这个 socket，明文 http 没法再交给 HttpClient；真要支持再自己包一层 Socket。
Future<ConnectionTask<Socket>> _socks5(String host, int port, Uri target) async {
  final task = await Socket.startConnect(host, port);
  Future<Socket> tunnel() async {
    final s = await task.socket;
    final buf = <int>[];
    Completer<void>? more;
    final sub = s.listen((d) {
      buf.addAll(d);
      more?.complete();
      more = null;
    }, onError: (Object e) {
      more?.completeError(e);
      more = null;
    }, onDone: () {
      more?.completeError(const SocketException('SOCKS5 代理断开了连接'));
      more = null;
    });
    Future<List<int>> take(int n) async {
      while (buf.length < n) {
        await (more = Completer<void>()).future;
      }
      final out = buf.sublist(0, n);
      buf.removeRange(0, n);
      return out;
    }

    try {
      if (target.scheme != 'https') throw const SocketException('SOCKS5 代理只支持 https 地址');
      s.add([5, 1, 0]);
      if ((await take(2))[1] != 0) throw const SocketException('SOCKS5 代理要求认证');
      final name = utf8.encode(target.host);
      s.add([5, 1, 0, 3, name.length, ...name, target.port >> 8, target.port & 0xff]);
      final head = await take(4);
      if (head[1] != 0) throw SocketException('SOCKS5 代理连不上目标（${head[1]}）');
      await take(switch (head[3]) { 1 => 6, 4 => 18, _ => (await take(1))[0] + 2 });
      sub.pause();
      return await SecureSocket.secure(s, host: target.host);
    } catch (_) {
      s.destroy();
      rethrow;
    }
  }

  return ConnectionTask.fromSocket(tunnel(), task.cancel);
}

class ModelHttp {
  ModelHttp({
    this.userAgent = 'zizhuan/0.1',
    this.streaming = false,
    String? proxy,
  }) // 没有 UA 会被 Cloudflare 前置拦截（403 error 1010，docs/03）
  : _proxy = proxy, _c = _client(proxy);
  HttpClient _c;
  final String userAgent;
  final bool streaming; // 模型请求边写边收（App 里开；测试的假客户端不开，照旧走 [postJson]）
  String? _proxy;

  /// normalizeProxy 的结果（"http://…" / "socks5://…"）；null = 按环境变量（手机上没有，就是直连）。
  String? get proxy => _proxy;

  /// 换代理：之后的请求用新客户端；旧的等手上的请求做完再关，空闲连接不会被带到新设置里。
  set proxy(String? v) {
    if (v == _proxy) return;
    final old = _c;
    _proxy = v;
    _c = _client(v);
    old.close();
  }

  Future<HttpOutcome> postJson(
    Uri uri,
    String bearer,
    Object body, {
    Duration total = const Duration(seconds: 30),
    Map<String, String> headers = const {},
  }) => _request('POST', uri, bearer, body, total, headers);

  Future<HttpOutcome> getJson(
    Uri uri,
    String bearer, {
    Duration total = const Duration(seconds: 30),
    Map<String, String> headers = const {},
  }) => _request('GET', uri, bearer, null, total, headers);

  Future<HttpOutcome> _request(
    String method,
    Uri uri,
    String bearer,
    Object? body,
    Duration total,
    Map<String, String> headers,
  ) async {
    final sw = Stopwatch()..start();
    HttpClientRequest? req;
    try {
      return await () async {
        req = await _c.openUrl(method, uri);
        req!
          ..followRedirects = false
          ..headers.set(HttpHeaders.acceptHeader, 'application/json')
          ..headers.set(HttpHeaders.userAgentHeader, userAgent);
        if (bearer.isNotEmpty) {
          req!.headers.set(HttpHeaders.authorizationHeader, 'Bearer $bearer');
        }
        headers.forEach((name, value) => req!.headers.set(name, value));
        if (body != null) {
          req!
            ..headers.contentType = ContentType.json
            ..add(utf8.encode(jsonEncode(body)));
        }
        final res = await req!.close();
        final raw = await utf8.decodeStream(res);
        Object? parsed;
        try {
          parsed = jsonDecode(raw);
        } on FormatException {
          parsed = {'_nonjson': raw.length > 200 ? raw.substring(0, 200) : raw};
        }
        final out = HttpOutcome(res.statusCode, parsed, sw.elapsed);
        if (res.statusCode == 429) out.retryAfterSec = int.tryParse(res.headers.value('retry-after') ?? '');
        return out;
      }().timeout(total);
    } on TimeoutException {
      req?.abort();
      return HttpOutcome(null, null, sw.elapsed, ProviderErrorKind.timeout);
    } on IOException catch (e) {
      return HttpOutcome(
        null,
        {'_transport': '$e'},
        sw.elapsed,
        ProviderErrorKind.network,
      );
    }
  }

  /// 边写边收（docs/progress-plan.md §2）：收到的拼回和 [postJson] 一样的整段回复，每收到一块调 [onPiece]。服务直接回整段 JSON 也认。
  /// 开始收以后 [idle] 没有动静 = 超时；[quiet] 没动静就试一下连不连得上，连着两次连不上就当场断开、报"网络"，不干等到 [total]。
  Future<HttpOutcome> postStream(
    Uri uri,
    String bearer,
    Object body, {
    required OnPiece onPiece,
    Duration total = const Duration(seconds: 120),
    Duration idle = const Duration(seconds: 90),
    Duration quiet = const Duration(seconds: 12),
    Map<String, String> headers = const {},
  }) async {
    final sw = Stopwatch()..start(), out = Completer<HttpOutcome>(), reply = StreamReply(onPiece);
    HttpClientRequest? req;
    StreamSubscription<String>? sub;
    Timer? grace;
    var last = Duration.zero, checked = Duration.zero, tick = Duration.zero, started = false, checking = false;
    Duration? woke;
    void finish(HttpOutcome r) {
      if (!out.isCompleted) out.complete(r);
    }

    HttpOutcome broken(ProviderErrorKind kind, [String why = '']) => HttpOutcome(null, {'_transport': why}, sw.elapsed, kind);
    final watch = Timer.periodic(quiet ~/ 6, (_) async {
      if (out.isCompleted) return;
      // 隔了很久才又跳：App 被系统冻住过，连接多半已经没了。等几秒看有没有存着的，没有就重发，不干等
      if (sw.elapsed - tick > quiet) woke = sw.elapsed;
      tick = sw.elapsed;
      if (woke != null && last < woke! && sw.elapsed - woke! > quiet ~/ 4) return finish(broken(ProviderErrorKind.network, 'frozen'));
      if (sw.elapsed > total || started && sw.elapsed - last > idle) return finish(broken(ProviderErrorKind.timeout));
      final since = last > checked ? last : checked;
      if (checking || sw.elapsed - since < quiet) return;
      checking = true;
      final mark = last;
      var ok = await reach(uri);
      if (!ok && !out.isCompleted) {
        await Future<void>.delayed(quiet ~/ 4);
        ok = await reach(uri);
      }
      checked = sw.elapsed;
      checking = false;
      if (!ok && last == mark) finish(broken(ProviderErrorKind.network, 'unreachable'));
    });
    unawaited(() async {
      try {
        req = await _c.openUrl('POST', uri);
        if (out.isCompleted) return req!.abort();
        req!
          ..followRedirects = false
          ..headers.set(HttpHeaders.acceptHeader, 'text/event-stream, application/json')
          ..headers.set(HttpHeaders.userAgentHeader, userAgent);
        if (bearer.isNotEmpty) req!.headers.set(HttpHeaders.authorizationHeader, 'Bearer $bearer');
        headers.forEach((name, value) => req!.headers.set(name, value));
        req!
          ..headers.contentType = ContentType.json
          ..add(utf8.encode(jsonEncode(body)));
        final res = await req!.close(), raw = StringBuffer();
        last = sw.elapsed;
        started = true;
        var sse = res.headers.contentType?.mimeType == 'text/event-stream';
        HttpOutcome whole() {
          if (sse && reply.body != null) return HttpOutcome(res.statusCode, reply.body, sw.elapsed);
          final text = raw.toString();
          Object? parsed;
          try {
            parsed = jsonDecode(text);
          } on FormatException {
            parsed = {'_nonjson': text.length > 200 ? text.substring(0, 200) : text};
          }
          return HttpOutcome(res.statusCode, parsed, sw.elapsed)..retryAfterSec = res.statusCode == 429 ? int.tryParse(res.headers.value('retry-after') ?? '') : null;
        }

        sub = res.transform(const Utf8Decoder(allowMalformed: true)).transform(const LineSplitter()).listen((line) {
          last = sw.elapsed;
          if (!sse && raw.isEmpty && (line.startsWith('data:') || line.startsWith('event:'))) sse = true; // 有的服务类型写错了
          if (!sse) {
            raw.writeln(line);
            return;
          }
          reply.line(line);
          if (reply.closed) {
            finish(whole());
          } else if (reply.done) {
            grace ??= Timer(const Duration(seconds: 3), () => finish(whole())); // 等一下用量那一块；连接不关也不一直等
          }
        }, onError: (Object e) => finish(broken(ProviderErrorKind.network, '$e')), onDone: () {
          // 流式的没看到结束标记就断了：内容不全，按网络断开算
          finish(sse && !reply.done ? broken(ProviderErrorKind.network, 'cut') : whole());
        }, cancelOnError: true);
      } on IOException catch (e) {
        finish(broken(ProviderErrorKind.network, '$e'));
      }
    }());
    final r = await out.future;
    watch.cancel();
    grace?.cancel();
    req?.abort();
    unawaited(sub?.cancel());
    return r;
  }

  /// 现在连不连得上这个服务：不带密钥的普通请求，有任何回应就算连得上。经代理时也走代理。
  Future<bool> reach(Uri uri) async => (await _request('GET', uri.replace(path: '/', query: ''), '', null, const Duration(seconds: 6), const {})).status != null;

  /// 下载一个文件到 [path]（App 更新的安装包）：跟随重定向（GitHub 的下载地址会跳到 CDN），边下边写，走同一个代理。
  /// 返回 null = 成功；否则是失败原因（HTTP 状态或网络错误）。失败时删掉写了一半的文件。
  Future<String?> download(Uri uri, String path, {void Function(int got, int total)? onProgress, Duration total = const Duration(minutes: 10)}) async {
    final file = File(path);
    try {
      return await () async {
        final req = await _c.getUrl(uri);
        req
          ..followRedirects = true
          ..maxRedirects = 5
          ..headers.set(HttpHeaders.userAgentHeader, userAgent);
        final res = await req.close();
        if (res.statusCode != 200) {
          await res.drain<void>();
          return 'HTTP ${res.statusCode}';
        }
        final sink = file.openWrite();
        var got = 0;
        try {
          await for (final chunk in res) {
            sink.add(chunk);
            got += chunk.length;
            onProgress?.call(got, res.contentLength);
          }
        } finally {
          await sink.close();
        }
        return null;
      }().timeout(total);
    } on TimeoutException {
      if (file.existsSync()) file.deleteSync();
      return 'timeout';
    } on IOException catch (e) {
      if (file.existsSync()) file.deleteSync();
      return '$e'.split('\n').first;
    }
  }

  void close() => _c.close(force: true);
}

/// Cloudflare Workers AI：clef（决策）。
class CloudflareAi {
  CloudflareAi(this.http, {required this.account, required this.token});
  final ModelHttp http;
  final String account, token;

  Future<(Map? result, ProviderErrorKind? error, Duration elapsed)> run(
    String model,
    Object body,
  ) async {
    final r = await http.postJson(
      Uri.parse(
        'https://host1.example.invalid/client/v4/accounts/$account/ai/run/$model',
      ),
      token,
      body,
      total: const Duration(seconds: 60),
    );
    if (r.status == null) return (null, r.transport, r.elapsed);
    final env = classifyCloudflare(r.status!, r.body);
    return env == null
        ? ((r.body as Map)['result'] as Map, null, r.elapsed)
        : (null, env, r.elapsed);
  }

  /// clef：questions 每批 ≤ 20；返回每题 {choice, confidence, probabilities}，并检查选项合法、概率和为 1。
  Future<(Map<String, Map>? answers, String? problem, Duration elapsed)> ask(
    Map state,
    Map<String, Map> questions,
  ) async {
    assert(questions.length <= 20);
    final (res, err, el) = await run('@cf/cloudflare/clef', {
      'state': state,
      'questions': questions,
    });
    if (err != null) return (null, 'envelope: ${err.name}', el);
    final answers = res!['answers'];
    if (answers is! Map) return (null, 'missing answers', el);
    for (final e in questions.entries) {
      final a = answers[e.key];
      if (a is! Map) return (null, 'missing answer ${e.key}', el);
      final keys = ((e.value['criteria'] as Map?) ?? const {}).keys.toSet();
      if (keys.isNotEmpty && !keys.contains(a['choice'])) {
        return (null, '${e.key}: choice ${a['choice']} not in options', el);
      }
      final probs = a['probabilities'];
      if (probs is Map && keys.isNotEmpty) {
        final sum = probs.values.fold<double>(
          0,
          (s, v) => s + (v as num).toDouble(),
        );
        if ((sum - 1).abs() > .02 || !keys.every(probs.containsKey)) {
          return (null, '${e.key}: probabilities invalid (sum $sum)', el);
        }
      }
    }
    return (answers.cast<String, Map>(), null, el);
  }

  /// 设置页的最小连通性检查；无凭据不发请求。
  Future<(bool ok, String? problem, Duration elapsed)> testConnection() async {
    if (account.trim().isEmpty || token.trim().isEmpty) {
      return (false, 'credentials', Duration.zero);
    }
    final (answers, problem, elapsed) = await ask(
      {'probe': 'ready'},
      {
        'probe': {
          'type': 'choice',
          'instructions': 'Select the option equal to `probe`.',
          'criteria': {'ready': 'ready', 'other': 'other'},
        },
      },
    );
    return (
      problem == null && answers?['probe']?['choice'] == 'ready',
      problem,
      elapsed,
    );
  }
}
