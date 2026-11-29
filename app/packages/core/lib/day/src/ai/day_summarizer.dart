// 全天整理的模型调用（docs/m3-day-summary-plan §4.2–4.3）：只请求一次，校验不过返修一轮；不自动换模型，失败交给队列退避。
import 'dart:convert';

import '../day_summary_check.dart';
import '../day_summary_context.dart';
import '../day_summary_runner.dart';
import '../../../infra/src/ai/clients.dart';
import 'day_summary_v1_assets.dart';
import '../../../infra/src/ai/envelope.dart';
import '../../../infra/src/ai/model_config.dart';
import '../../../infra/src/ai/model_call.dart';

const daySummaryModelSetting = 'day_summary_model';
const defaultDaySummaryModel = 'claude-haiku-4-5-20251001'; // 2026-11-29 起 gemini 停用，暂用（docs/03 §1.7）

class ModelDaySummarizer implements DaySummarizer {
  ModelDaySummarizer(this.http, this.cfg, {required this.key, required this.model});
  final ModelHttp http;
  final ModelConfig cfg; // 地址与接口格式沿用卡片识别的设置
  final String key, model;

  @override
  bool get hasCredentials => key.trim().isNotEmpty;

  @override
  Future<DaySummaryOutcome> summarize(DayInput input, {required Future<void> Function() beforeRequest}) async {
    final x = ModelCall(http, ModelConfig(baseUrl: cfg.baseUrl, format: cfg.format, model: model),
        key: key, systemPrompt: daySummaryV1Prompt, jsonSchema: daySummaryV1Schema, schemaName: daySummaryV1PromptVersion,
        beforeRequest: beforeRequest, maxTokens: 16384, reasoningEffort: null, timeout: const Duration(seconds: 300)); // 实验最长 161 s
    final user = {'role': 'user', 'content': input.userMessage()};
    var reply = await x.request([user]);
    if (reply.error != null) return DaySummaryOutcome(error: reply.error);
    var check = checkDaySummary(reply.raw, input);
    if (!check.ok) {
      reply = await x.request([
        user,
        {'role': 'assistant', 'content': jsonEncode(reply.raw)},
        {'role': 'user', 'content': '上一次的输出没有通过校验，请修正后重新输出完整的 JSON。错误：\n${check.all.map((e) => '- $e').join('\n')}'},
      ]);
      if (reply.error != null) return DaySummaryOutcome(error: reply.error);
      check = checkDaySummary(reply.raw, input);
    }
    if (check.hard.isNotEmpty) return const DaySummaryOutcome(error: ProviderErrorKind.schemaViolation);
    return DaySummaryOutcome(items: buildDayItems(reply.raw as Map, input, model: model), model: model);
  }
}
