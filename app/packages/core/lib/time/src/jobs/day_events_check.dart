// 挂大事任务输出的校验（2026-12-11 从想法任务拆出）。纯函数，不读写数据库。
// 卡片与大事编号都在快照里才留，去重。sonnet-5 经中转会把数组写成 JSON 字符串（ai-roles §8.3）：先解码再校验；缺 links 当没有。
import 'dart:convert';

import '../../../infra/src/ai/json_schema.dart' show schemaErrors;
import '../ai/day_events_assets.dart';
import 'day_events_input.dart';

typedef EventLink = ({String cardId, int cardRevision, String eventId});

/// [structural] 非空 = 结构不对（不是对象、缺字段、类型错），可以拿去返修一次；[dropped] 是逐条丢掉的原因（不返修）。
typedef DayEventsCheck = ({List<EventLink> links, List<String> dropped, List<String> structural});

DayEventsCheck checkDayEvents(Object? raw, EventDayInput input) {
  if (raw is Map) {
    final m = Map<String, Object?>.from(raw);
    if (m['links'] case final String text) {
      try {
        m['links'] = jsonDecode(text);
      } on FormatException {
        // 解不开：留给 schema 报结构错误
      }
    }
    m.putIfAbsent('links', () => const []);
    raw = m;
  }
  final structural = schemaErrors(raw, dayEventsSchema);
  if (structural.isNotEmpty) return (links: const [], dropped: const [], structural: structural);
  final links = <EventLink>[], dropped = <String>[];
  for (final l in ((raw as Map)['links'] as List).cast<Map>()) {
    final card = input.cardByKey[l['card']], event = input.eventByKey[l['event']];
    if (card == null || event == null) {
      dropped.add('编号不存在 ${l['card']}→${l['event']}');
    } else if (!links.any((x) => x.cardId == card.id && x.eventId == event.id)) {
      links.add((cardId: card.id, cardRevision: card.revision, eventId: event.id));
    }
  }
  return (links: links, dropped: dropped, structural: const []);
}
