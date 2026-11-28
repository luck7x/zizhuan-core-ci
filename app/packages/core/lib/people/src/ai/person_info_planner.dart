import 'dart:convert';

import '../../../infra/src/ai/clients.dart';
import '../../../infra/src/ai/envelope.dart';
import '../../../infra/src/ai/model_config.dart';
import '../../../infra/src/ai/model_call.dart';
import 'person_info_v1_assets.dart';

class PersonInfoQuota implements Exception {}

class PersonInfoOutcome {
  const PersonInfoOutcome({
    this.suggestions = const [],
    this.error,
    this.quota = false,
  });
  final List<Map> suggestions;
  final ProviderErrorKind? error;
  final bool quota;
}

class PersonInfoPlanner {
  PersonInfoPlanner(
    this.http, {
    required this.base,
    required this.key,
    required this.model,
    this.format = ApiFormat.chat,
  });
  final ModelHttp http;
  final String base, key, model;
  final ApiFormat format;
  bool get hasCredentials => key.trim().isNotEmpty;
  factory PersonInfoPlanner.fromConfig(
    ModelHttp http,
    ModelConfig config, {
    required String key,
  }) => PersonInfoPlanner(
    http,
    base: config.baseUrl,
    key: key,
    model: config.model,
    format: config.format,
  );

  Future<PersonInfoOutcome> plan(
    Map<String, Object?> context, {
    required Future<void> Function() beforeRequest,
  }) async {
    if (!hasCredentials) {
      return const PersonInfoOutcome(error: ProviderErrorKind.auth);
    }
    try {
      final reply = await ModelCall(
        http,
        ModelConfig(baseUrl: base, format: format, model: model),
        key: key,
        systemPrompt: personInfoV1Prompt,
        jsonSchema: personInfoV1Schema,
        schemaName: personInfoV1PromptVersion,
        beforeRequest: beforeRequest,
      ).requestWithFallback(cardMessages(jsonEncode(context), '证据各自附有来源记录；不要推算缺失日期'));
      if (reply.error != null) return PersonInfoOutcome(error: reply.error);
      final raw = reply.raw;
      if (raw is! Map ||
          raw['suggestions'] is! List ||
          (raw['suggestions'] as List).any((v) => v is! Map)) {
        return const PersonInfoOutcome(error: ProviderErrorKind.badResponse);
      }
      return PersonInfoOutcome(
        suggestions: (raw['suggestions'] as List).cast<Map>(),
      );
    } on PersonInfoQuota {
      return const PersonInfoOutcome(quota: true);
    } catch (_) {
      return const PersonInfoOutcome(error: ProviderErrorKind.network);
    }
  }
}
