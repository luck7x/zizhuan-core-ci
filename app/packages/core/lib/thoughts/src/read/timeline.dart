// 想法页的读模型（docs/thoughts-plan.md §4 搜索、§5 T5）：编年时间线（归属日倒序，同一天按 sort_utc_ms 倒序）、搜索、来源行要的来源卡状态。
// 只读别的模块的表（cards、thought_candidates 是自己的），不写。
import '../../../infra/src/db/store.dart';

/// 时间线上的一条想法。
class ThoughtView {
  const ThoughtView({required this.id, required this.logicalDate, required this.sortUtcMs, required this.source, required this.body,
      required this.revision, this.edited = false, this.trigger, this.obstacle, this.originText, this.cardId, this.cardDeleted = false,
      this.partial = false, this.sourceChanged = false, this.cardDate, this.cardContent});
  final String id, logicalDate, source, body; // source：direct / ai / card_manual
  final int sortUtcMs, revision;
  final bool edited; // 来自卡片、正文改过（不是原文）
  final String? trigger, obstacle;
  final String? originText; // 收下时的原文片段（直接写的为 null）
  final String? cardId; // 来源卡还在库里（含回收站）；直接写的、来源卡彻底删除后为 null
  final bool cardDeleted; // 来源卡在回收站
  final bool partial; // 只是卡片的一段；判断不了（来源卡改过）时 false
  final bool sourceChanged; // 来源卡在收下之后改过（版本号变了）：显示"原卡片改过"，点开看当前版本；想法本身不变
  final String? cardDate; // 来源卡现在的归属日（改了输入时间可能移到别的日子；想法的日期不跟着变）
  final String? cardContent; // 来源卡现在的原文（回收站里的只读页用）

  bool get direct => source == 'direct';
}

/// LIKE 的包含匹配：`%`、`_` 与转义符本身按字面（配 `ESCAPE '\'`）。
String likeContains(String q) => '%${q.replaceAllMapped(RegExp(r'[\\%_]'), (m) => '\\${m[0]}')}%';

/// 未删除的想法；[query] 非空时只要正文、触发场景、困难里含它的（参数化 LIKE，按字面匹配）。
Future<List<ThoughtView>> readThoughtTimeline(Store s, {String query = ''}) async {
  final q = query.trim(), like = likeContains(q);
  final rows = await s.q(
    'SELECT t.*, c.content AS card_content, c.revision AS card_now_revision, c.deleted_utc_ms AS card_deleted_utc_ms, c.record_date AS card_date, k.whole_card '
    'FROM thoughts t LEFT JOIN cards c ON c.id = t.card_id LEFT JOIN thought_candidates k ON k.id = t.candidate_id '
    'WHERE t.deleted_utc_ms IS NULL'
    "${q.isEmpty ? '' : r" AND (t.body LIKE ? ESCAPE '\' OR t.trigger_text LIKE ? ESCAPE '\' OR t.obstacle_text LIKE ? ESCAPE '\')"} "
    'ORDER BY t.logical_date DESC, t.sort_utc_ms DESC, t.id DESC',
    [if (q.isNotEmpty) ...[like, like, like]],
  );
  return [
    for (final r in rows)
      ThoughtView(
        id: r['id'] as String,
        logicalDate: r['logical_date'] as String,
        sortUtcMs: r['sort_utc_ms'] as int,
        source: r['source'] as String,
        body: r['body'] as String,
        revision: r['revision'] as int,
        edited: r['edited'] == 1,
        trigger: r['trigger_text'] as String?,
        obstacle: r['obstacle_text'] as String?,
        originText: r['origin_text'] as String?,
        cardId: r['card_id'] as String?,
        cardDeleted: r['card_deleted_utc_ms'] != null,
        sourceChanged: r['card_now_revision'] != null && r['card_now_revision'] != r['card_revision'],
        cardDate: r['card_date'] as String?,
        cardContent: r['card_content'] as String?,
        partial: switch (r['whole_card']) {
          final int w => w == 0, // 收下的候选：AI 标了整卡与否
          _ => r['card_now_revision'] == r['card_revision'] && r['card_content'] is String &&
              (r['card_content'] as String).trim() != r['origin_text'], // 手动划的：来源卡没改过才比得出
        },
      ),
  ];
}
