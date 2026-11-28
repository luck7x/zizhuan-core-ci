// 设置页"代理"：填法换算；HTTP 代理与 SOCKS5 代理真的被用上（本机假代理，不连外网）。
import 'dart:convert';
import 'dart:io';

import 'package:test/test.dart';
import 'package:zizhuan_core/infra/src/ai/clients.dart';

void main() {
  test('填法：空 = 直连；端口 = 本机；地址:端口原样；类型按选项，带 http:// / socks5:// 时以它为准；填错 = null', () {
    expect(normalizeProxy('  '), '');
    expect(normalizeProxy('7890'), 'http://127.0.0.1:7890');
    expect(normalizeProxy('7891', socks: true), 'socks5://127.0.0.1:7891');
    expect(normalizeProxy('10.0.2.2:7890'), 'http://10.0.2.2:7890');
    expect(normalizeProxy('socks5://192.168.1.5:1080/'), 'socks5://192.168.1.5:1080');
    expect(normalizeProxy('http://127.0.0.1:7897', socks: true), 'http://127.0.0.1:7897');
    expect([normalizeProxy('0'), normalizeProxy('70000'), normalizeProxy('abc'), normalizeProxy('192.0.2.1:'), normalizeProxy('ftp://x:1')],
        [null, null, null, null, null]);
  });

  test('HTTP 代理：请求发到代理（绝对地址）；换了代理之后不再经过旧的', () async {
    final seen = <String>[];
    Future<HttpServer> fake(String name) async {
      final s = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      s.listen((r) {
        seen.add('$name ${r.uri}');
        r.response
          ..headers.contentType = ContentType.json
          ..write(jsonEncode({'via': name}))
          ..close();
      });
      return s;
    }

    final a = await fake('a'), b = await fake('b');
    final h = ModelHttp(proxy: 'http://127.0.0.1:${a.port}');
    final uri = Uri.parse('http://provider.invalid/v1/models');
    expect([(await h.getJson(uri, 'k')).body, seen], [{'via': 'a'}, ['a http://provider.invalid/v1/models']]);
    h.proxy = 'http://127.0.0.1:${b.port}';
    expect((await h.getJson(uri, 'k')).body, {'via': 'b'});
    expect(seen, hasLength(2));
    h.close();
    await a.close(force: true);
    await b.close(force: true);
  });

  test('SOCKS5 代理：不带认证的问候、按域名 CONNECT 目标；之后在隧道里做 TLS（假代理接着断开 → 网络错误）', () async {
    final server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    final got = <List<int>>[];
    server.listen((c) {
      final buf = <int>[];
      c.listen((d) {
        buf.addAll(d);
        if (got.isEmpty && buf.length >= 3) {
          got.add(buf.sublist(0, 3));
          buf.removeRange(0, 3);
          c.add([5, 0]);
        }
        if (got.length == 1 && buf.length >= 5 && buf.length >= 7 + buf[4]) {
          got.add(List.of(buf));
          c.add([5, 0, 0, 1, 127, 0, 0, 1, 0, 80]);
          c.destroy();
        }
      });
    });
    final h = ModelHttp(proxy: 'socks5://127.0.0.1:${server.port}');
    final r = await h.getJson(Uri.parse('https://provider.example/v1/models'), 'k');
    expect(r.transport, isNotNull);
    expect(got, [
      [5, 1, 0],
      [5, 1, 0, 3, 16, ...utf8.encode('provider.example'), 1, 187], // 443
    ]);
    final plain = await h.getJson(Uri.parse('http://provider.example/v1/models'), 'k');
    expect('${(plain.body as Map)['_transport']}', contains('只支持 https'));
    h.close();
    await server.close();
  });
}
