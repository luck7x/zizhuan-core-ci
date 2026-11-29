// 待看的想法（docs/thoughts-plan.md §5 T5、ai-roles-plan §4）：AI 划出、还没处理的候选。待收列表只放 7 天内首次出现的；
// 满 7 天的从待收里收起（不是状态，仍是 open），当天页照样显示。
import '../../../infra/src/db/store.dart';

const thoughtInboxDays = 7;

class CandidateView {
  const CandidateView({required this.id, required this.logicalDate, required this.cardId, required this.cardContent, required this.revision,
      required this.cardRevision, required this.spanStart, required this.spanEnd, required this.wholeCard, required this.inputUtcMs,
      required this.firstSeenUtcMs});
  final String id, logicalDate, cardId, cardContent;
  final int revision, cardRevision, spanStart, spanEnd, inputUtcMs, firstSeenUtcMs;
  final bool wholeCard;

  String get text => cardContent.substring(spanStart, spanEnd);
  bool collapsedAt(int nowUtcMs) => nowUtcMs - firstSeenUtcMs >= thoughtInboxDays * 86400000;
}

/// open 的候选，来源卡未删除且版本对得上（卡片变了协作者会让候选失效；这里再挡一次，不显示对不上的位置）。
/// [inboxAt] 非空 = 待收列表：只要那一刻还没满 7 天的；[logicalDate] 非空 = 当天页：那一天的全部（含收起的）。
/// 归属日倒序，同一天按来源卡输入时间倒序、卡内按位置。
Future<List<CandidateView>> readOpenCandidates(Store s, {int? inboxAt, String? logicalDate}) async {
  final rows = await s.q(
    'SELECT k.*, c.content, c.input_utc_ms FROM thought_candidates k '
    'JOIN cards c ON c.id = k.card_id AND c.deleted_utc_ms IS NULL AND c.revision = k.card_revision '
    "WHERE k.state = 'open'${inboxAt == null ? '' : ' AND k.first_seen_utc_ms > ?'}${logicalDate == null ? '' : ' AND k.logical_date = ?'} "
    'ORDER BY k.logical_date DESC, c.input_utc_ms DESC, k.span_start, k.id',
    [if (inboxAt != null) inboxAt - thoughtInboxDays * 86400000, ?logicalDate],
  );
  return [
    for (final r in rows)
      if ((r['span_end'] as int) <= (r['content'] as String).length)
        CandidateView(
          id: r['id'] as String,
          logicalDate: r['logical_date'] as String,
          cardId: r['card_id'] as String,
          cardContent: r['content'] as String,
          revision: r['revision'] as int,
          cardRevision: r['card_revision'] as int,
          spanStart: r['span_start'] as int,
          spanEnd: r['span_end'] as int,
          wholeCard: r['whole_card'] == 1,
          inputUtcMs: r['input_utc_ms'] as int,
          firstSeenUtcMs: r['first_seen_utc_ms'] as int,
        ),
  ];
}
