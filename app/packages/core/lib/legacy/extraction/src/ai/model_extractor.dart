// 逐卡抽取的模型适配：在通用结构化调用（infra/src/ai/model_call.dart）之上，默认用 extract_v3 的提示词与 schema。
import 'dart:convert';

import 'package:crypto/crypto.dart';

import '../../../../infra/src/ai/clients.dart';
import '../../../../infra/src/ai/model_call.dart';
import '../../../../infra/src/ai/model_config.dart';
import 'extract_v3_assets.dart';
import 'extractor.dart';

class ModelExtractor implements ChatExtractor {
  ModelExtractor(ModelHttp http, ModelConfig cfg,
      {required String key, String? systemPrompt, Map? jsonSchema, String? schemaName, Future<void> Function()? beforeRequest,
      int maxTokens = 2048, String? reasoningEffort = 'none', Duration timeout = const Duration(seconds: 120)})
      : _call = ModelCall(http, cfg,
            key: key,
            systemPrompt: systemPrompt ?? extractV3Prompt,
            jsonSchema: jsonSchema ?? extractV3Schema,
            schemaName: schemaName ?? extractV3PromptVersion,
            beforeRequest: beforeRequest,
            maxTokens: maxTokens,
            reasoningEffort: reasoningEffort,
            timeout: timeout);
  final ModelCall _call;

  @override
  Future<ExtractReply> extract(String text, String inputIso, {List<String> repairErrors = const []}) =>
      _call.requestWithFallback(cardMessages(text, inputIso, repairErrors: repairErrors));

  /// 只发一次，不降级（见 [ModelCall.request]）。
  Future<ExtractReply> request(List<Map<String, Object?>> messages) => _call.request(messages);
}

/// 逐卡识别任务的配置指纹：地址（去尾斜杠）、接口格式、模型、抽取提示词版本；不含密钥。
/// 原 ModelConfig.hash，搬到这里后算法与结果逐字节不变。
String extractionConfigHash(ModelConfig cfg) =>
    sha256.convert(utf8.encode(jsonEncode([cfg.baseUrl.replaceAll(RegExp(r'/+$'), ''), cfg.format.name, cfg.model, extractV3PromptVersion]))).toString();
