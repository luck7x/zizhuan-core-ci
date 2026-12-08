// 卡片详情"AI 总结想法"（用户 2026-12-07 定）：用户主动点，AI 读这一张卡，总结出 0～3 条想法（想法本身 + 卡片里写到的触发场景、困难），
// 每条标明依据的原文小句。只给建议：App 里先看、可改、勾选后才经 ThoughtCommands.saveFromCard 存（来源段落 = 依据的小句）。
// 不进后台队列、不占每日额度（用户每点一次才调用一次）；模型与地址、密钥同想法任务。
import 'dart:convert';

import '../../../base/src/clauses.dart';
import '../../../infra/src/ai/clients.dart';
import '../../../infra/src/ai/envelope.dart';
import '../../../infra/src/ai/model_call.dart';
import '../../../infra/src/ai/model_config.dart';

const cardThoughtsPromptVersion = 'card_thoughts_v1';

const cardThoughtsPrompt = '''你是日记 App 的想法助手。"我"主动请你从一张日记卡片里总结出"想法"。严格按 JSON Schema 输出。

什么算想法："我"对自己、对生活、对做事方法的领悟、判断、反思、打算，或者提醒自己的话。单纯记事（去了哪、吃了什么）、单纯的情绪宣泄不算。

输入是这张卡片的原文，按小句编号（s1、s2……）。
- thoughts：0～3 条。卡片里没有想法就给空数组，不要硬凑。
- from、to：这条想法依据的原文小句编号，from 不晚于 to，是连续的一段。
- thought：用"我"的口吻，把这个想法简洁地说清楚，一两句话、不超过 60 字。忠于原意：不添加原文没有的观点，不说教，不评价"我"。
- trigger：原文写到了是什么场景、什么事让"我"想到这个，就简短写出（不超过 40 字）；没写到填空字符串，不要猜。
- obstacle：原文写到了"我"目前最大的困难或卡住的地方，就简短写出（不超过 40 字）；没写到填空字符串，不要猜。''';

const cardThoughtsSchema = {
  'type': 'object',
  'additionalProperties': false,
  'required': ['thoughts'],
  'properties': {
    'thoughts': {
      'type': 'array',
      'items': {
        'type': 'object',
        'additionalProperties': false,
        'required': ['from', 'to', 'thought', 'trigger', 'obstacle'],
        'properties': {
          'from': {'type': 'string'},
          'to': {'type': 'string'},
          'thought': {'type': 'string'},
          'trigger': {'type': 'string'},
          'obstacle': {'type': 'string'},
        },
      },
    },
  },
};

/// 一条建议：依据的原文位置（UTF-16，左闭右开）、总结出的想法、触发场景、困难（没写到为 null）。
typedef CardThoughtSuggestion = ({int start, int end, String thought, String? trigger, String? obstacle});

/// 卡片原文按小句编号（s1、s2……）后的用户消息与小句位置。
({String message, List<(int, int)> clauses}) cardThoughtsInput(String text) {
  final clauses = splitClauses(text);
  return (
    message: ['卡片原文（按小句编号）：', for (final (i, (a, b)) in clauses.indexed) 's${i + 1} ${text.substring(a, b).trim()}'].join('\n'),
    clauses: clauses,
  );
}

/// 校验模型输出：编号不在原文里、顺序反了、没有想法的条目丢掉（不返修）；整份不是 {thoughts: [...]} 时返回 null。
/// 想法超过 200 字、两项补充超过 100 字时截断。模型把数组写成字符串时照样认。
List<CardThoughtSuggestion>? checkCardThoughts(Object? raw, List<(int, int)> clauses) {
  Object? unstring(Object? v) {
    if (v is! String) return v;
    try {
      return jsonDecode(v);
    } on FormatException {
      return v;
    }
  }

  final list = raw is Map ? unstring(raw['thoughts']) : null;
  if (list is! List) return null;
  int? index(Object? id) => id is String && RegExp(r'^s(\d+)$').hasMatch(id.trim()) ? int.parse(id.trim().substring(1)) - 1 : null;
  String cut(String t, int max) => t.length > max ? t.substring(0, max) : t;
  String? note(Object? v) => v is String && v.trim().isNotEmpty ? cut(v.trim(), 100) : null;
  final out = <CardThoughtSuggestion>[];
  for (final item in list) {
    if (item is! Map) continue;
    final a = index(item['from']), b = index(item['to']), thought = item['thought'];
    if (a == null || b == null || a < 0 || b < a || b >= clauses.length || thought is! String || thought.trim().isEmpty) continue;
    out.add((start: clauses[a].$1, end: clauses[b].$2, thought: cut(thought.trim(), 200), trigger: note(item['trigger']), obstacle: note(item['obstacle'])));
  }
  return out.take(3).toList();
}

/// 请求一次（不重试、不返修）。没有小句时不请求、返回空。
Future<({List<CardThoughtSuggestion>? items, ProviderErrorKind? error})> askCardThoughts(ModelHttp http, ModelConfig cfg,
    {required String key, required String model, required String text}) async {
  final input = cardThoughtsInput(text);
  if (input.clauses.isEmpty) return (items: const <CardThoughtSuggestion>[], error: null);
  final r = await ModelCall(
    http,
    ModelConfig(baseUrl: cfg.baseUrl, format: cfg.format, model: model),
    key: key,
    systemPrompt: cardThoughtsPrompt,
    jsonSchema: cardThoughtsSchema,
    schemaName: cardThoughtsPromptVersion,
    maxTokens: 2048,
    reasoningEffort: null,
    timeout: const Duration(seconds: 120),
  ).request([{'role': 'user', 'content': input.message}]);
  if (r.error != null) return (items: null, error: r.error);
  final items = checkCardThoughts(r.raw, input.clauses);
  return items == null ? (items: null, error: ProviderErrorKind.badResponse) : (items: items, error: null);
}

/// 调用失败时给人看的一句话。
String cardThoughtsError(ProviderErrorKind? e) => switch (e) {
      ProviderErrorKind.auth => '密钥不被接受，请到设置里检查',
      ProviderErrorKind.paymentRequired => '账户余额不足',
      ProviderErrorKind.network || ProviderErrorKind.timeout || ProviderErrorKind.unavailable => '连不上识别服务，稍后再试',
      _ => '这次没总结出来，再试一次',
    };
