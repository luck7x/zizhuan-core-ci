// 按天认人的模型调用（docs/extraction-retire-plan.md §3）：通用结构化调用只发一次、不隐含降级；返修与重试由执行者控制。
// 地址、接口格式、密钥、模型都用识别服务的设置（实验就是按它跑的）。
import '../../../infra/src/ai/clients.dart';
import '../../../infra/src/ai/model_call.dart';
import '../../../infra/src/ai/model_config.dart';
import '../../../infra/src/ai/model_route.dart' show ModelEndpoint;
import 'person_network_assets.dart' show dayPeopleV3Prompt, dayPeopleV3PromptVersion, dayPeopleV3Schema;

abstract interface class DayPeopleModel {
  bool get hasCredentials;

  /// [beforeRequest] 在每次真正发请求前调用（核对租约、预占额度）；它抛异常时原样抛出、不发请求。
  Future<ModelReply> request(List<Map<String, Object?>> messages, {required Future<void> Function() beforeRequest});
}

class ModelDayPeople implements DayPeopleModel {
  ModelDayPeople(this.http, this.cfg, {required this.key, this.timeout = const Duration(seconds: 120), this.fallbacks = const []});
  final List<ModelEndpoint> fallbacks; // 主模型彻底失败后依次试（docs/ai-service-plan.md §2）
  final ModelHttp http;
  final ModelConfig cfg;
  final String key;
  final Duration timeout;

  @override
  bool get hasCredentials => key.trim().isNotEmpty;

  @override
  Future<ModelReply> request(List<Map<String, Object?>> messages, {required Future<void> Function() beforeRequest}) => ModelCall(
        http,
        cfg,
        key: key,
        systemPrompt: dayPeopleV3Prompt,
        jsonSchema: dayPeopleV3Schema,
        schemaName: dayPeopleV3PromptVersion,
        beforeRequest: beforeRequest,
        maxTokens: 8192, // v3 连泛称、公众人物等也逐条列出并分类，比 v2 长
        timeout: timeout,
        fallbacks: fallbacks,
      ).request(messages);
}
