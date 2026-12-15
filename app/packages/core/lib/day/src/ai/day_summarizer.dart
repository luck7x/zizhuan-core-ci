// 全天整理的模型调用（docs/m3-day-summary-plan §4.2–4.3）：只请求一次，校验不过返修一轮；不自动换模型，失败交给队列退避。
import 'dart:convert';

import '../day_summary_check.dart';
import '../day_summary_context.dart';
import '../day_summary_runner.dart';
import '../../../infra/src/ai/clients.dart';
import 'day_summary_v1_assets.dart';
import 'day_summary_v2_assets.dart';
import '../../../infra/src/ai/envelope.dart';
import '../../../infra/src/ai/model_config.dart';
import '../../../infra/src/ai/model_route.dart' show ModelEndpoint;
import '../../../infra/src/ai/model_call.dart';

const daySummaryModelSetting = 'day_summary_model';
const defaultDaySummaryModel = ''; // 空 = 和识别模型相同（不内置模型，2026-12-07）

class ModelDaySummarizer implements DaySummarizer {
  ModelDaySummarizer(this.http, this.cfg, {required this.key, required this.model, this.v2 = false, this.fallbacks = const []});
  final List<ModelEndpoint> fallbacks; // 主模型彻底失败后依次试（docs/ai-service-plan.md §2）
  final ModelHttp http;
  final ModelConfig cfg; // 地址与接口格式沿用卡片识别的设置
  final String key, model;

  /// 提示词 v2：多"他自己的事"（docs/day-layer-plan.md §5.2）；基础层仍按 v1 校验与返修，others 单独校验。
  final bool v2;

  @override
  bool get hasCredentials => key.trim().isNotEmpty;

  @override
  Future<DaySummaryOutcome> summarize(DayInput input, {required Future<void> Function() beforeRequest}) async {
    final x = ModelCall(http, ModelConfig(baseUrl: cfg.baseUrl, format: cfg.format, model: model),
        key: key, systemPrompt: v2 ? daySummaryV2Prompt : daySummaryV1Prompt, jsonSchema: v2 ? daySummaryV2Schema : daySummaryV1Schema,
        schemaName: v2 ? daySummaryV2PromptVersion : daySummaryV1PromptVersion,
        beforeRequest: beforeRequest, maxTokens: 16384, reasoningEffort: null, timeout: const Duration(seconds: 300), fallbacks: fallbacks); // 实验最长 161 s
    final user = {'role': 'user', 'content': input.userMessage()};
    var reply = await x.request([user]);
    if (reply.error != null) return DaySummaryOutcome(error: reply.error);
    Object? base(Object? raw) => v2 && raw is Map ? dayBaseOf(raw) : raw;
    var check = checkDaySummary(base(reply.raw), input);
    if (!check.ok) {
      reply = await x.request([
        user,
        {'role': 'assistant', 'content': jsonEncode(reply.raw)},
        {'role': 'user', 'content': '上一次的输出没有通过校验，请修正后重新输出完整的 JSON。错误：\n${check.all.map((e) => '- $e').join('\n')}'},
      ]);
      if (reply.error != null) return DaySummaryOutcome(error: reply.error);
      check = checkDaySummary(base(reply.raw), input);
    }
    if (check.hard.isNotEmpty) return const DaySummaryOutcome(error: ProviderErrorKind.schemaViolation);
    final raw = reply.raw as Map;
    return DaySummaryOutcome(
        items: buildDayItems(base(raw) as Map, input, model: model, prompt: v2 ? daySummaryV2PromptVersion : daySummaryV1PromptVersion,
            others: v2 ? checkDayOthers(raw['others'], input) : null),
        model: model);
  }
}
