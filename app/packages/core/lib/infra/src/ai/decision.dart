// 决策模型（Cloudflare clef）调用的公共约定：每次实际请求前的回调、请求失败。人物与事件线共用。
// 由原 ai/thread_decider.dart 拆出（原 BeforeThreadRequest、ThreadDecisionError），architecture §4.1。
import 'envelope.dart';

/// 每次实际服务请求前调用，由任务统一校验租约、上下文及额度；抛错即不发请求。
typedef BeforeDecisionRequest = Future<void> Function();

class DecisionError implements Exception {
  const DecisionError(this.kind);
  final ProviderErrorKind kind;
}
