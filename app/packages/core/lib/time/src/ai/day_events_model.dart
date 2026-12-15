// 挂大事任务的模型调用（2026-12-11 从想法任务拆出，ai-roles §8.3）：通用结构化调用（infra/src/ai/model_call.dart 的 request，只发一次、不隐含降级），
// 提示词与 schema 用 day_events_v2。模型名与卡片识别相同（由装配注入）；返修与重试由执行者控制（jobs/day_events_runner.dart）。
import '../../../infra/src/ai/clients.dart';
import '../../../infra/src/ai/model_call.dart';
import '../../../infra/src/ai/model_config.dart';
import '../../../infra/src/ai/model_route.dart' show ModelEndpoint;
import 'day_events_assets.dart';

abstract interface class DayEventsModel {
  bool get hasCredentials;
  String get model;

  /// [beforeRequest] 在每次真正发请求前调用（核对租约、预占额度）；它抛异常时原样抛出、不发请求。
  Future<ModelReply> request(List<Map<String, Object?>> messages, {required Future<void> Function() beforeRequest});
}

class ModelDayEvents implements DayEventsModel {
  ModelDayEvents(this.http, this.cfg, {required this.key, required this.model, this.timeout = const Duration(seconds: 300), this.fallbacks = const []});
  final List<ModelEndpoint> fallbacks; // 主模型彻底失败后依次试（docs/ai-service-plan.md §2）
  final ModelHttp http;
  final ModelConfig cfg; // 地址与接口格式沿用卡片识别的设置
  final String key;
  @override
  final String model;
  final Duration timeout;

  @override
  bool get hasCredentials => key.trim().isNotEmpty;

  @override
  Future<ModelReply> request(List<Map<String, Object?>> messages, {required Future<void> Function() beforeRequest}) => ModelCall(
        http,
        ModelConfig(baseUrl: cfg.baseUrl, format: cfg.format, model: model),
        key: key,
        systemPrompt: dayEventsPrompt,
        jsonSchema: dayEventsSchema,
        schemaName: dayEventsPromptVersion,
        beforeRequest: beforeRequest,
        maxTokens: 2048,
        reasoningEffort: null,
        timeout: timeout,
        fallbacks: fallbacks,
      ).request(messages);
}
