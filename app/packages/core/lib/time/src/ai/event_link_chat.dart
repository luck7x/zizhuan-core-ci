// 大事页"跟 AI 说"（ai-roles §6.3，用户 2026-12-06 定）：用户用一句话说哪些卡片该挂、哪些不算，AI 给出要挂上 / 移出的卡片，
// 多轮直到满意。每轮把大事、它期间的卡片（标明挂没挂）和对话记录一起发出去；结果由 BigEventCommands.applyChatLinks 按用户的意思写。
// 不进后台队列、不占每日额度（用户每说一句才调用一次）。
import 'dart:convert';

import '../../../base/src/logical_day.dart' show utcMsToWall;
import '../../../infra/src/ai/clients.dart';
import '../../../infra/src/ai/envelope.dart';
import '../../../infra/src/ai/json_schema.dart' show schemaErrors;
import '../../../infra/src/ai/model_call.dart';
import '../../../infra/src/ai/model_config.dart';
import '../../../infra/src/ai/model_route.dart' show ModelEndpoint;
import '../../../infra/src/db/store.dart';

const eventChatMaxCards = 120, eventChatCardChars = 160;

const eventChatPrompt = '''你在帮用户（"我"）整理哪些日记卡片属于"我"的一件"大事"。大事是"我"正在花时间做的一件长期的事。你只做标注：不改写、不总结卡片。严格按 JSON Schema 输出。

输入：这件大事（名称、说明、起止）；这段时间的卡片，每张有编号（如 k3）、日期时间、现在挂没挂、原文（太长的截断了）；然后是"我"和你之前的对话，最后一句是"我"刚说的。

1. 按"我"最新这句话（结合之前的对话）决定：link 是要新挂上的卡片编号，unlink 是要移出的卡片编号。只能用列表里的编号；已经挂着的不要放进 link，没挂的不要放进 unlink。
2. "我"说的是一类卡片时（比如"11 月头几天写论文的都算""跟小陈有关的都不算"），把列表里符合的都找出来；拿不准的不动，在 reply 里说一声。
3. "我"只是在问问题、或者说得不清楚时，不改（两个数组都空），在 reply 里问清楚。
4. reply 用一两句中文说你改了什么（"挂上了 11 月 2 日、3 日两张，移出了 11 月 4 日帮小陈调设备那张"），不要客套。"我"看不到编号，reply 里不要写 k1 这样的编号，用日期和几个字指明是哪张。''';

const eventChatSchema = {
  'type': 'object',
  'additionalProperties': false,
  'required': ['reply', 'link', 'unlink'],
  'properties': {
    'reply': {'type': 'string'},
    'link': {'type': 'array', 'items': {'type': 'string'}},
    'unlink': {'type': 'array', 'items': {'type': 'string'}},
  },
};

typedef EventChatCard = ({String key, String id, bool linked, String line});

class EventChatContext {
  EventChatContext(this.header, this.cards);
  final String header;
  final List<EventChatCard> cards;
  late final Map<String, EventChatCard> byKey = {for (final c in cards) c.key: c};

  /// [history]：(是不是"我"说的, 原话)，最后一条是"我"刚说的。
  String userMessage(List<(bool, String)> history) => [
        header,
        '卡片（编号 日期 时间 · 挂没挂：原文）：',
        if (cards.isEmpty) '（这段时间没有卡片）',
        for (final c in cards) c.line,
        '对话：',
        for (final (mine, text) in history) '${mine ? '我' : '你'}：$text',
      ].join('\n');
}

/// 大事期间（开始日 – 结束日或今天）的未删卡片，最近的 [eventChatMaxCards] 张，按时间排；已挂着的不论日期都带上。
Future<EventChatContext?> readEventChatContext(Store s, String eventId, {required String today, required String tz}) async {
  final e = (await s.q('SELECT * FROM big_events WHERE id=? AND deleted_utc_ms IS NULL', [eventId])).firstOrNull;
  if (e == null) return null;
  final end = e['ended_date'] as String? ?? today;
  final rows = await s.q('''
SELECT c.id, c.content, c.input_utc_ms, c.record_date, l.state = 'linked' AS linked FROM cards c
LEFT JOIN card_event_links l ON l.card_id = c.id AND l.big_event_id = ?
WHERE c.deleted_utc_ms IS NULL AND (l.state = 'linked' OR c.record_date BETWEEN ? AND ?)
ORDER BY c.input_utc_ms DESC, c.id LIMIT $eventChatMaxCards''', [eventId, e['started_date'], end]);
  final cards = [
    for (final (i, r) in rows.reversed.indexed)
      () {
        final w = utcMsToWall(tz, r['input_utc_ms'] as int), text = (r['content'] as String).replaceAll(RegExp(r'\s+'), ' ').trim();
        final cut = text.length > eventChatCardChars ? '${text.substring(0, eventChatCardChars)}…' : text, linked = r['linked'] == 1;
        return (key: 'k${i + 1}', id: r['id'] as String, linked: linked,
            line: '[k${i + 1}] ${w.month}月${w.day}日 ${w.hour}:${w.minute.toString().padLeft(2, '0')} · ${linked ? '已挂' : '没挂'}：$cut');
      }(),
  ];
  final note = (e['note'] as String).isEmpty ? '' : '；说明：${e['note']}';
  final span = e['status'] == 'active' ? '进行中，${e['started_date']} 开始' : '已结束，${e['started_date']} – ${e['ended_date']}';
  return EventChatContext('大事：${e['name']}（$span$note）', cards);
}

typedef EventChatTurn = ({String reply, List<String> link, List<String> unlink});

/// 校验并换成卡片 id：编号不存在的丢掉；已挂的不再挂、没挂的不用移出。结构不对返回 null。
/// 数组被写成 JSON 字符串时先解开（sonnet-5 经中转会这样，ai-roles §8.3）。
EventChatTurn? resolveEventChat(Object? raw, EventChatContext ctx) {
  if (raw is Map) {
    raw = Map<String, Object?>.from(raw);
    for (final k in const ['link', 'unlink']) {
      if (raw[k] case final String text) {
        try {
          raw[k] = jsonDecode(text);
        } on FormatException {
          // 解不开：下面按结构不对处理
        }
      }
    }
  }
  if (schemaErrors(raw, eventChatSchema).isNotEmpty) return null;
  final m = raw as Map;
  List<String> pick(String field, bool linked) => {
        for (final k in (m[field] as List).cast<String>())
          if (ctx.byKey[k] case final c? when c.linked == linked) c.id,
      }.toList();
  return (reply: (m['reply'] as String).trim(), link: pick('link', false), unlink: pick('unlink', true));
}

/// 一轮对话的模型调用（结构化输出，只发一次）。
Future<ModelReply> askEventChat(ModelHttp http, ModelConfig cfg,
        {required String key, required String model, required String message, List<ModelEndpoint> fallbacks = const []}) =>
    ModelCall(
      http,
      ModelConfig(baseUrl: cfg.baseUrl, format: cfg.format, model: model),
      key: key,
      systemPrompt: eventChatPrompt,
      jsonSchema: eventChatSchema,
      schemaName: 'event_link_chat_v1',
      maxTokens: 2048,
      reasoningEffort: null,
      timeout: const Duration(seconds: 120),
      fallbacks: fallbacks,
    ).request([{'role': 'user', 'content': message}]);

/// 调用失败时给人看的一句话。
String eventChatError(ProviderErrorKind? e) => switch (e) {
      ProviderErrorKind.auth => '密钥不被接受，请到设置里检查',
      ProviderErrorKind.paymentRequired => '账户余额不足',
      ProviderErrorKind.network || ProviderErrorKind.timeout || ProviderErrorKind.unavailable => '连不上识别服务，稍后再试',
      _ => '没听明白，换个说法试试',
    };
