// 每天读一遍、每一对的来龙去脉与 AI 人物画像的模型调用（2026-12-14）：通用结构化调用（infra/src/ai/model_call.dart 的 request，只发一次、不隐含降级；
// Messages 格式没给工具调用时它会从文字取 JSON 或重发一次）。地址、接口格式、密钥沿用识别服务；模型名由装配注入
// （前两个用识别模型，画像用设置里的"画像模型"，没填就用识别模型）。返修与重试由执行者控制。
import '../../../infra/src/ai/clients.dart';
import '../../../infra/src/ai/model_call.dart';
import '../../../infra/src/ai/model_config.dart';
import '../../../infra/src/ai/model_route.dart' show ModelEndpoint;
import 'person_network_assets.dart';

/// 设置里的"画像模型"（JSON 字符串；空 = 用识别模型）。
const portraitModelSetting = 'portrait_model';

abstract interface class StructuredTaskModel {
  bool get hasCredentials;
  String get model;

  /// [beforeRequest] 在每次真正发请求前调用（核对租约）；它抛异常时原样抛出、不发请求。
  Future<ModelReply> request(List<Map<String, Object?>> messages, {required Future<void> Function() beforeRequest});
}

class ModelStructuredTask implements StructuredTaskModel {
  ModelStructuredTask(this.http, this.cfg,
      {required this.key, required this.model, required this.prompt, required this.schema, required this.schemaName, required this.maxTokens,
      this.timeout = const Duration(seconds: 300), this.fallbacks = const []});
  final List<ModelEndpoint> fallbacks; // 主模型彻底失败后依次试（docs/ai-service-plan.md §2）
  final ModelHttp http;
  final ModelConfig cfg;
  final String key, prompt, schemaName;
  @override
  final String model;
  final Map<String, dynamic> schema;
  final int maxTokens;
  final Duration timeout;

  @override
  bool get hasCredentials => key.trim().isNotEmpty;

  @override
  Future<ModelReply> request(List<Map<String, Object?>> messages, {required Future<void> Function() beforeRequest}) => ModelCall(
        http,
        ModelConfig(baseUrl: cfg.baseUrl, format: cfg.format, model: model),
        key: key,
        systemPrompt: prompt,
        jsonSchema: schema,
        schemaName: schemaName,
        beforeRequest: beforeRequest,
        maxTokens: maxTokens,
        reasoningEffort: null,
        timeout: timeout,
        fallbacks: fallbacks,
      ).request(messages);
}

/// 每天读一遍（一天记下的事，输出每条一两句）。
ModelStructuredTask dayNotesModel(ModelHttp http, ModelConfig cfg, {required String key, required String model, List<ModelEndpoint> fallbacks = const []}) =>
    ModelStructuredTask(http, cfg,
        key: key, model: model, prompt: dayNotesPrompt, schema: dayNotesSchema, schemaName: dayNotesPromptVersion, maxTokens: 8192, fallbacks: fallbacks);

/// 每一对人写一次来龙去脉（输入是两人之间记下的事，输出短）。
ModelStructuredTask pairStoryModel(ModelHttp http, ModelConfig cfg, {required String key, required String model, List<ModelEndpoint> fallbacks = const []}) =>
    ModelStructuredTask(http, cfg,
        key: key, model: model, prompt: pairStoryPrompt, schema: pairStorySchema, schemaName: pairStoryPromptVersion, maxTokens: 8192, fallbacks: fallbacks);

/// 把全部人主动连一遍（输入是全部人的资料和账，可能几万字；输出几十对）。
ModelStructuredTask peopleWebModel(ModelHttp http, ModelConfig cfg, {required String key, required String model, List<ModelEndpoint> fallbacks = const []}) =>
    ModelStructuredTask(http, cfg,
        key: key, model: model, prompt: peopleWebPrompt, schema: peopleWebSchema, schemaName: peopleWebPromptVersion, maxTokens: 16000,
        timeout: const Duration(seconds: 300), fallbacks: fallbacks);

/// 自画像和一路走来：输入是逐日条目（可能几万字），输出和人物画像差不多长。
ModelStructuredTask selfPortraitModel(ModelHttp http, ModelConfig cfg, {required String key, required String model, List<ModelEndpoint> fallbacks = const []}) =>
    ModelStructuredTask(http, cfg,
        key: key, model: model, prompt: selfPortraitPrompt, schema: selfPortraitSchema, schemaName: selfPortraitPromptVersion, maxTokens: 32000,
        timeout: const Duration(seconds: 600), fallbacks: fallbacks);

/// 一个人的画像：输出长（实验里一人几千字），画像模型（如 Fable）的思考一直开着、也占输出额度，上限给足。
ModelStructuredTask portraitModel(ModelHttp http, ModelConfig cfg, {required String key, required String model, List<ModelEndpoint> fallbacks = const []}) =>
    ModelStructuredTask(http, cfg,
        key: key, model: model, prompt: personPortraitPrompt, schema: personPortraitSchema, schemaName: personPortraitPromptVersion, maxTokens: 32000,
        timeout: const Duration(seconds: 600), fallbacks: fallbacks);

/// 写完的画像逐句校对（人物画像和自画像共用；docs/autobiography-plan.md §7.3）：只交回要改的句子，输出短。
ModelStructuredTask portraitProofModel(ModelHttp http, ModelConfig cfg, {required String key, required String model, List<ModelEndpoint> fallbacks = const []}) =>
    ModelStructuredTask(http, cfg,
        key: key, model: model, prompt: portraitProofPrompt, schema: portraitProofSchema, schemaName: portraitProofPromptVersion, maxTokens: 16000,
        timeout: const Duration(seconds: 600), fallbacks: fallbacks);

/// 一天的"他 / 她"各指谁和资料线索（docs/person-views-plan.md §3）：输入是一整天的卡片，输出每个代词一条，和关系证据差不多长。
ModelStructuredTask pronounsModel(ModelHttp http, ModelConfig cfg, {required String key, required String model, List<ModelEndpoint> fallbacks = const []}) =>
    ModelStructuredTask(http, cfg,
        key: key, model: model, prompt: dayPronounsPrompt, schema: dayPronounsSchema, schemaName: dayPronounsPromptVersion, maxTokens: 8192,
        fallbacks: fallbacks);

/// 和 AI 聊聊 TA 的一句（docs/person-views-plan.md §4）：画像模型；输入和画像差不多长，回答不长，但思考也占输出额度。
ModelStructuredTask personChatModel(ModelHttp http, ModelConfig cfg, {required String key, required String model, List<ModelEndpoint> fallbacks = const []}) =>
    ModelStructuredTask(http, cfg,
        key: key, model: model, prompt: personChatPrompt, schema: personChatSchema, schemaName: personChatPromptVersion, maxTokens: 16000,
        timeout: const Duration(seconds: 300), fallbacks: fallbacks);

/// 和 AI 聊聊自己的一句（docs/autobiography-plan.md §7.3 D）：同一个模型，材料是逐日条目和自画像。
ModelStructuredTask selfChatModel(ModelHttp http, ModelConfig cfg, {required String key, required String model, List<ModelEndpoint> fallbacks = const []}) =>
    ModelStructuredTask(http, cfg,
        key: key, model: model, prompt: selfChatPrompt, schema: selfChatSchema, schemaName: selfChatPromptVersion, maxTokens: 16000,
        timeout: const Duration(seconds: 300), fallbacks: fallbacks);

/// 和 AI 聊同路人（docs/control-plan.md §3）：一个对话聊所有人。
ModelStructuredTask peopleChatModel(ModelHttp http, ModelConfig cfg, {required String key, required String model, List<ModelEndpoint> fallbacks = const []}) =>
    ModelStructuredTask(http, cfg,
        key: key, model: model, prompt: peopleChatPrompt, schema: peopleChatSchema, schemaName: peopleChatPromptVersion, maxTokens: 8192, fallbacks: fallbacks);

/// 把较早的几轮对话压成摘要（同一个模型）。
ModelStructuredTask personChatCompactModel(ModelHttp http, ModelConfig cfg,
        {required String key, required String model, List<ModelEndpoint> fallbacks = const []}) =>
    ModelStructuredTask(http, cfg,
        key: key, model: model, prompt: personChatCompactPrompt, schema: personChatCompactSchema, schemaName: personChatCompactPromptVersion,
        maxTokens: 8192, timeout: const Duration(seconds: 300), fallbacks: fallbacks);
