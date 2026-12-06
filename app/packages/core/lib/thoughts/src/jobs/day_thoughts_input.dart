// 想法任务的输入快照（docs/thoughts-plan.md §1 模型输入白名单、§5 T4b）：这一天未删卡片的 id、revision、原文与小句表，别的都不读。
// 小句编号 c<卡片序号>.<小句序号>（卡片按记录时间排序），位置是原文里的 UTF-16 下标，与 base/src/clauses.dart 同一切法。
// 用户消息格式与实验（lab/day-understand-exp/run_thoughts.py、run_events.py）一致：提示词是对着这个格式调的。
// 有进行中的大事时，开头列出来（E1、E2……），模型顺带把卡片挂到大事上（ai-roles §6.3、§8.3）。
import '../../../base/src/clauses.dart';
import '../../../base/src/logical_day.dart';
import '../../../cards/src/day_cards.dart';
import '../../../cards/src/images.dart' show imageNoteLine;
import '../../../infra/src/db/store.dart';

class ThoughtClause {
  const ThoughtClause(this.id, this.cardKey, this.start, this.end);
  final String id, cardKey; // c3.2、c3
  final int start, end; // 原文里的 UTF-16 位置，左闭右开
}

class ThoughtCard {
  ThoughtCard({required this.key, required this.id, required this.revision, required this.text, required this.inputUtcMs,
      required this.tz, required this.boundaryMin, required this.clauses, this.notes = const []});
  final String key, id, text, tz;
  final int revision, inputUtcMs, boundaryMin;
  final List<ThoughtClause> clauses;
  final List<String> notes; // 图片说明行（card-images-plan §4）：给挂大事参考，没有小句号、不能划
}

typedef ThoughtEvent = ({String key, String id, String name, String note}); // key：E1、E2……

/// 进行中的大事（时间模块提供，装配层注入：assembly.dart 的 dayThoughtsRunner）。
typedef BigEventsForThoughts = Future<List<({String id, String name, String note})>> Function(Store s);

class ThoughtDayInput {
  ThoughtDayInput(this.date, this.hash, this.cards, {this.events = const []});
  final String date, hash; // hash = 当天卡片的内容指纹（cards/src/day_cards.dart）；大事不进指纹（新建大事不重跑旧日子）
  final List<ThoughtCard> cards;
  final List<ThoughtEvent> events;
  late final Map<String, ThoughtEvent> eventByKey = {for (final e in events) e.key: e};

  late final Map<String, ThoughtClause> clauseById = {for (final c in cards) for (final k in c.clauses) k.id: k};
  late final Map<String, int> clauseOrder = {for (final (i, id) in clauseById.keys.indexed) id: i};
  late final Map<String, ThoughtCard> cardByKey = {for (final c in cards) c.key: c};

  String userMessage() {
    String hm(int min) => '${(min ~/ 60).toString().padLeft(2, '0')}:${(min % 60).toString().padLeft(2, '0')}';
    final boundary = cards.first.boundaryMin;
    final lines = [
      if (events.isNotEmpty) ...['进行中的大事：', for (final e in events) e.note.isEmpty ? '${e.key} ${e.name}' : '${e.key} ${e.name}：${e.note}'],
      '日期：$date（这一天从 ${hm(boundary)} 到次日 ${hm(boundary)}）',
      '卡片（按记录时间）：',
    ];
    for (final c in cards) {
      final w = utcMsToWall(c.tz, c.inputUtcMs);
      final next = dayOf(w).isAfter(DateTime.parse('${date}T00:00:00Z'));
      lines.add('[${c.key}] 记录于 ${next ? '次日 ' : ''}${hm(w.hour * 60 + w.minute)}');
      lines.addAll([for (final k in c.clauses) '${k.id} ${c.text.substring(k.start, k.end)}']);
      lines.addAll(c.notes);
    }
    return lines.join('\n');
  }
}

/// 读这一天的快照；没有卡片返回 null（任务只收尾，不调用模型）。给了 [events] 才带上进行中的大事。
Future<ThoughtDayInput?> readThoughtDayInput(Store s, String date, {BigEventsForThoughts? events}) async {
  final rows = await dayCards(s, date);
  if (rows.isEmpty) return null;
  final cards = [
    for (final (i, r) in rows.indexed)
      () {
        final key = 'c${i + 1}', text = r['content'] as String;
        return ThoughtCard(key: key, id: r['id'] as String, revision: r['revision'] as int, text: text, inputUtcMs: r['input_utc_ms'] as int,
            tz: r['input_tz'] as String, boundaryMin: r['day_boundary_min'] as int,
            clauses: [for (final (j, (a, b)) in splitClauses(text).indexed) ThoughtClause('$key.${j + 1}', key, a, b)],
            notes: [for (final n in imageNotesOfRow(r)) imageNoteLine(n, r['input_tz'] as String, date)]);
      }(),
  ];
  return ThoughtDayInput(date, dayHashOf(rows), cards, events: [
    if (events != null)
      for (final (i, e) in (await events(s)).indexed) (key: 'E${i + 1}', id: e.id, name: e.name, note: e.note),
  ]);
}
