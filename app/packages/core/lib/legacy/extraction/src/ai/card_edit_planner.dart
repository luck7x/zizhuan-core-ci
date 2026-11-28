import 'dart:convert';

import '../../../../infra/src/ai/model_config.dart';
import 'model_extractor.dart';

import '../corrections/card_edits.dart' show CardEditContext;
import '../../../../infra/src/ai/clients.dart';
import 'edit_v1_assets.dart';
import '../../../../infra/src/ai/envelope.dart';

class CardEditOutcome {
  const CardEditOutcome({this.raw, this.problem});
  final Object? raw;
  final String? problem;
}

class CardEditPlanner {
  CardEditPlanner(
    this.http, {
    required this.base,
    required this.key,
    required this.model,
    this.format = ApiFormat.chat,
  });
  final ModelHttp http;
  final String base, key, model;
  final ApiFormat format;
  factory CardEditPlanner.fromConfig(
    ModelHttp http,
    ModelConfig cfg, {
    required String key,
  }) => CardEditPlanner(
    http,
    base: cfg.baseUrl,
    key: key,
    model: cfg.model,
    format: cfg.format,
  );

  Future<CardEditOutcome> plan(CardEditContext ctx, String instruction) async {
    if (key.trim().isEmpty) {
      return const CardEditOutcome(problem: '请先在设置里填写识别服务密钥。');
    }
    try {
      final response =
          await ModelExtractor(
            http,
            ModelConfig(baseUrl: base, format: format, model: model),
            key: key,
            systemPrompt: editV1Prompt,
            jsonSchema: editV1Schema,
            schemaName: editV1PromptVersion,
          ).extract(
            jsonEncode({'context': ctx.toJson(), 'instruction': instruction}),
            ctx.inputTime,
          );
      final error = response.error;
      if (error != null) {
        return CardEditOutcome(
          problem: switch (error) {
            ProviderErrorKind.auth => '识别服务密钥或地址不正确，请检查设置。',
            ProviderErrorKind.paymentRequired => '识别服务余额不足。',
            ProviderErrorKind.rateLimited => '识别服务请求过多，请稍后再试。',
            ProviderErrorKind.badResponse ||
            ProviderErrorKind.schemaViolation => '模型返回的修改方案不合规，请换一句话再试。',
            _ => '识别服务暂时不可用，请稍后再试。',
          },
        );
      }
      return CardEditOutcome(raw: response.raw);
    } catch (_) {
      return const CardEditOutcome(problem: '无法取得有效修改方案，请检查网络或换一句话再试。');
    }
  }
}
