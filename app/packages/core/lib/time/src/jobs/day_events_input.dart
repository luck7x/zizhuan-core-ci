// 挂大事任务的输入快照（2026-12-11 从想法任务拆出）：进行中的大事（E1、E2……）与这一天未删卡片的 id、revision、原文、小句表、图片说明。
// 小句编号 c<卡片序号>.<小句序号>（卡片按记录时间排序），与 base/src/clauses.dart 同一切法；挂的时候只写卡片编号。
// 用户消息格式与实验（lab/day-understand-exp/run_events.py）一致：提示词是对着这个格式调的。
import '../../../base/src/clauses.dart';
import '../../../base/src/logical_day.dart';
import '../../../cards/src/day_cards.dart';
import '../../../cards/src/images.dart' show imageNoteLine;
import '../../../infra/src/db/store.dart';
import '../read/big_events.dart' show activeBigEventsForAi;

class EventDayCard {
  EventDayCard({required this.key, required this.id, required this.revision, required this.text, required this.inputUtcMs,
      required this.tz, required this.clauses, this.notes = const []});
  final String key, id, text, tz; // key：c1、c2……
  final int revision, inputUtcMs;
  final List<(String, int, int)> clauses; // (c3.2, 起, 止)：原文里的 UTF-16 位置，左闭右开
  final List<String> notes; // 图片说明行（card-images-plan §4）：没有小句号
}

typedef EventDayEvent = ({String key, String id, String name, String note}); // key：E1、E2……

class EventDayInput {
  EventDayInput(this.date, this.hash, this.boundaryMin, this.cards, this.events);
  final String date, hash; // hash = 当天卡片的内容指纹（cards/src/day_cards.dart）；大事不进指纹（新建大事不重跑旧日子）
  final int boundaryMin;
  final List<EventDayCard> cards;
  final List<EventDayEvent> events;
  late final Map<String, EventDayEvent> eventByKey = {for (final e in events) e.key: e};
  late final Map<String, EventDayCard> cardByKey = {for (final c in cards) c.key: c};

  String userMessage() {
    String hm(int min) => '${(min ~/ 60).toString().padLeft(2, '0')}:${(min % 60).toString().padLeft(2, '0')}';
    final lines = [
      '进行中的大事：', for (final e in events) e.note.isEmpty ? '${e.key} ${e.name}' : '${e.key} ${e.name}：${e.note}',
      '日期：$date（这一天从 ${hm(boundaryMin)} 到次日 ${hm(boundaryMin)}）',
      '卡片（按记录时间）：',
    ];
    for (final c in cards) {
      final w = utcMsToWall(c.tz, c.inputUtcMs);
      final next = dayOf(w).isAfter(DateTime.parse('${date}T00:00:00Z'));
      lines.add('[${c.key}] 记录于 ${next ? '次日 ' : ''}${hm(w.hour * 60 + w.minute)}');
      lines.addAll([for (final (id, a, b) in c.clauses) '$id ${c.text.substring(a, b)}']);
      lines.addAll(c.notes);
    }
    return lines.join('\n');
  }
}

/// 读这一天的快照；没有卡片返回 null（任务只收尾，不调用模型）。
Future<EventDayInput?> readEventDayInput(Store s, String date) async {
  final rows = await dayCards(s, date);
  if (rows.isEmpty) return null;
  final cards = [
    for (final (i, r) in rows.indexed)
      () {
        final key = 'c${i + 1}', text = r['content'] as String;
        return EventDayCard(key: key, id: r['id'] as String, revision: r['revision'] as int, text: text, inputUtcMs: r['input_utc_ms'] as int,
            tz: r['input_tz'] as String, clauses: [for (final (j, (a, b)) in splitClauses(text).indexed) ('$key.${j + 1}', a, b)],
            notes: [for (final n in imageNotesOfRow(r)) imageNoteLine(n, r['input_tz'] as String, date)]);
      }(),
  ];
  return EventDayInput(date, dayHashOf(rows), rows.first['day_boundary_min'] as int, cards, [
    for (final (i, e) in (await activeBigEventsForAi(s)).indexed) (key: 'E${i + 1}', id: e.id, name: e.name, note: e.note),
  ]);
}
