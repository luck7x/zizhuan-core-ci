// 想法任务的模型调用：通用结构化调用（infra/src/ai/model_call.dart 的 request，只发一次、不隐含降级），提示词与 schema 用 day_thoughts_v2（v1 + 挂大事）。
// 模型名、超时由装配注入；返修与重试由执行者控制（day_thoughts_runner.dart）。
import '../../../infra/src/ai/clients.dart';
import '../../../infra/src/ai/model_call.dart';
import '../../../infra/src/ai/model_config.dart';
import 'day_thoughts_assets.dart';

/// 设置页"找想法用的模型"；没存过用默认（与全天整理同一个默认）。地址、接口格式、密钥与卡片识别相同。
const dayThoughtsModelSetting = 'day_thoughts_model';
const defaultDayThoughtsModel = 'claude-haiku-4-5-20251001'; // 2026-11-29 起 gemini 停用，暂用（docs/03 §1.7）

abstract interface class DayThoughtsModel {
  bool get hasCredentials;
  String get model;

  /// [beforeRequest] 在每次真正发请求前调用（核对租约、预占额度）；它抛异常时原样抛出、不发请求。
  Future<ModelReply> request(List<Map<String, Object?>> messages, {required Future<void> Function() beforeRequest});
}

class ModelDayThoughts implements DayThoughtsModel {
  ModelDayThoughts(this.http, this.cfg, {required this.key, required this.model, this.timeout = const Duration(seconds: 300)});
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
        systemPrompt: dayThoughtsPrompt,
        jsonSchema: dayThoughtsSchema,
        schemaName: dayThoughtsPromptVersion,
        beforeRequest: beforeRequest,
        maxTokens: 4096,
        reasoningEffort: null,
        timeout: timeout,
      ).request(messages);
}
