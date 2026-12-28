// 模型调用的路由（docs/ai-service-plan.md §2–§3，2026-12-15）：一次调用按候选链试（主服务主模型 → 主服务备用模型 → 备用服务），
// 前一个彻底失败才试下一个；彻底失败过的（服务, 模型）短时间内先跳过；同一服务地址的并发有上限，被限流后降下来。
// 和具体上游无关：上游正常时第一次就成功，这些都不会触发。每次实际请求的结果交给 [modelAttemptListener]（App 写进 api_calls）。
import 'dart:async';
import 'dart:collection';

import 'envelope.dart';
import 'model_config.dart';

/// 候选链上的一站：哪个服务（main / backup）、地址与接口格式与模型、密钥。
class ModelEndpoint {
  const ModelEndpoint({required this.service, required this.cfg, required this.key});
  final String service;
  final ModelConfig cfg;
  final String key;
  String get id => '${cfg.baseUrl}|${cfg.model}';
}

/// 一次实际 HTTP 请求的结果。error 为空 = 拿到了可用的回复。
typedef ModelAttempt = ({String service, String baseUrl, String model, int? status, ProviderErrorKind? error, int ms, int? inputTokens, int? outputTokens});

/// App 注册：记下每次实际请求（运行情况、成功率）。测试里为空。
void Function(ModelAttempt attempt)? modelAttemptListener;

/// 彻底失败过的（服务, 模型）在这段时间里先跳过（链上只剩它时照试）。
const breakerWindow = Duration(seconds: 60);
/// 被限流后，这个服务地址的并发降到 1 的时长。
const throttleWindow = Duration(minutes: 2);
const defaultConcurrency = 4; // 并发数量：设置里能改（docs/progress-plan.md §7，用户 2026-12-28 定的默认）

class _Route {
  final _openUntil = <String, DateTime>{};
  final _active = <String, int>{};
  final _waiting = <String, Queue<Completer<void>>>{};
  final _throttledUntil = <String, DateTime>{};
  DateTime Function() now = DateTime.now;
  int _concurrency = defaultConcurrency;
  int get concurrency => _concurrency;

  /// 改并发数量：调大了，正在排队的马上放行。
  set concurrency(int n) {
    _concurrency = n < 1 ? 1 : n;
    for (final q in _waiting.values) {
      while (q.isNotEmpty) {
        q.removeFirst().complete(); // 各自回到 [slot] 里再看一眼有没有名额，没有就接着排
      }
    }
  }

  bool skipped(ModelEndpoint e) => (_openUntil[e.id]?.isAfter(now())) ?? false;
  void trip(ModelEndpoint e) => _openUntil[e.id] = now().add(breakerWindow);
  void clear(ModelEndpoint e) => _openUntil.remove(e.id);
  void reopen() => _openUntil.clear(); // 用户点"现在重试"：跳过中的都再试

  int _limit(String host) => (_throttledUntil[host]?.isAfter(now()) ?? false) ? 1 : concurrency;
  void throttled(String host) => _throttledUntil[host] = now().add(throttleWindow);

  /// 占一个并发名额跑 [f]；名额满了就排队。
  Future<T> slot<T>(String host, Future<T> Function() f) async {
    while ((_active[host] ?? 0) >= _limit(host)) {
      final c = Completer<void>();
      _waiting.putIfAbsent(host, Queue.new).add(c);
      await c.future;
    }
    _active[host] = (_active[host] ?? 0) + 1;
    try {
      return await f();
    } finally {
      _active[host] = (_active[host] ?? 1) - 1;
      final q = _waiting[host];
      // 空出几个名额就放行几个：限流刚过去时一次放回到原来的并发，不是一个接一个
      for (var free = _limit(host) - _active[host]!; free > 0 && q != null && q.isNotEmpty; free--) {
        q.removeFirst().complete();
      }
    }
  }

  void reset() {
    _openUntil.clear();
    _active.clear();
    _waiting.clear();
    _throttledUntil.clear();
    now = DateTime.now;
    concurrency = defaultConcurrency;
  }
}

/// 进程内共享（所有执行者一起受限）。测试用 [resetModelRoute] 清掉。
final modelRoute = _Route();
void resetModelRoute() => modelRoute.reset();

/// 认证 / 欠费 / 被拦截：这个服务的其余候选也不用试了。
bool serviceDown(ProviderErrorKind? e) =>
    const {ProviderErrorKind.auth, ProviderErrorKind.paymentRequired, ProviderErrorKind.blockedUserAgent}.contains(e);
