// 想法对卡片变更的反应（docs/thoughts-plan.md §4 第一条）：标记那一天要重新找想法；open 候选跟着卡片走。
// 改正文：片段没变的候选搬到新位置（来源 revision、位置、自身 revision 更新，id 与 first_seen 不变），片段变了或映射有歧义转 invalidated(edited)；
// 同日改输入时间只更新来源 revision；跨日移动转 invalidated(moved)，新旧两天都标；删除转 invalidated(deleted)；
// 恢复时只把因删除失效、片段仍合法的重开。accepted / rejected 永不变。重新识别、彻底删除不标（彻底删除时候选随卡级联删除）。
import '../../base/src/text/text_mapping.dart';
import '../../cards/src/card_collaboration.dart';
import '../../infra/src/db/store.dart';
import 'commands/thoughts.dart' show coversWholeCard, thoughtTextHash;

/// 那一天有真实的卡片变化，想法任务到期后要重新跑。在调用方的事务里。
Future<void> markThoughtDayDirty(Store s, String date) => s.x(
  'INSERT INTO thought_days (logical_date, dirty_utc_ms) VALUES (?, ?) '
  'ON CONFLICT(logical_date) DO UPDATE SET dirty_utc_ms=excluded.dirty_utc_ms',
  [date, s.now],
);

class ThoughtCardCollaborator extends CardCollaborator {
  ThoughtCardCollaborator(this.s);
  final Store s;

  @override
  Future<void> apply(CardChange change, Object? prepared) async {
    switch (change.kind) {
      case CardChangeKind.create:
        await markThoughtDayDirty(s, change.after.single['record_date'] as String);
      case CardChangeKind.editText:
        final before = change.before.single, after = change.after.single;
        await markThoughtDayDirty(s, before['record_date'] as String);
        await _remap(after, TextMapping(before['content'] as String, after['content'] as String));
      case CardChangeKind.editInputTime:
        final before = change.before.single, after = change.after.single;
        final from = before['record_date'] as String, to = after['record_date'] as String;
        await markThoughtDayDirty(s, from);
        if (to != from) {
          await markThoughtDayDirty(s, to);
          await _invalidateOpen(after['id'] as String, 'moved');
        } else {
          await s.x(
            "UPDATE thought_candidates SET card_revision=?, revision=revision+1 WHERE card_id=? AND state='open'",
            [after['revision'], after['id']],
          );
        }
      case CardChangeKind.delete:
        final before = change.before.single;
        await markThoughtDayDirty(s, before['record_date'] as String);
        await _invalidateOpen(before['id'] as String, 'deleted');
      case CardChangeKind.restore:
        final after = change.after.single;
        await markThoughtDayDirty(s, after['record_date'] as String);
        await _reopenDeleted(after);
      case CardChangeKind.reanalyze || CardChangeKind.purge:
        break;
    }
  }

  Future<void> _invalidateOpen(String cardId, String reason) => s.x(
    "UPDATE thought_candidates SET state='invalidated', invalid_reason=?, resolved_utc_ms=?, revision=revision+1 WHERE card_id=? AND state='open'",
    [reason, s.now, cardId],
  );

  /// 改正文后：按位置搬过去、文字逐字相同才算对应得上（同卡重复文字靠位置区分，不靠"在别处唯一找到"）。整卡与否按新原文重算。
  Future<void> _remap(Row card, TextMapping m) async {
    final content = card['content'] as String, taken = <(int, int)>{}, moves = <(String, int, int)>[];
    for (final c in await s.q("SELECT * FROM thought_candidates WHERE card_id=? AND state='open' ORDER BY span_start, id", [card['id']])) {
      final r = m.mapRange(c['span_start'] as int, c['span_end'] as int);
      // 搬过去的位置已被另一条占了也算对应不上（同卡同区间只能有一条 open，不能让改卡片因为候选失败）
      if (r != null && thoughtTextHash(content.substring(r.$1, r.$2)) == c['text_hash'] && taken.add(r)) {
        moves.add((c['id'] as String, r.$1, r.$2));
      } else {
        await s.x(
          "UPDATE thought_candidates SET state='invalidated', invalid_reason='edited', resolved_utc_ms=?, revision=revision+1 WHERE id=?",
          [s.now, c['id']],
        );
      }
    }
    if (moves.isEmpty) return;
    // 唯一索引只管 open：要搬的先一起离开 open，再逐条写回新位置。逐条直接改会在中间撞上另一条还没搬走的旧位置
    // （"甲。乙。"两条候选、开头插字：第一条搬到第二条原来的位置），整笔改卡事务失败。
    await s.x(
      "UPDATE thought_candidates SET state='invalidated', invalid_reason='edited', resolved_utc_ms=? WHERE id IN (${List.filled(moves.length, '?').join(',')})",
      [s.now, for (final (id, _, _) in moves) id],
    );
    for (final (id, a, b) in moves) {
      await s.x(
        "UPDATE thought_candidates SET state='open', invalid_reason=NULL, resolved_utc_ms=NULL, card_revision=?, span_start=?, span_end=?, "
        'whole_card=?, revision=revision+1 WHERE id=?',
        [card['revision'], a, b, coversWholeCard(content, a, b) ? 1 : 0, id],
      );
    }
  }

  /// 恢复卡片：因删除而失效、来源版本没变、片段仍逐字对得上的候选重开（同卡同区间已有 open 的不重开）。
  Future<void> _reopenDeleted(Row card) async {
    final content = card['content'] as String;
    for (final c in await s.q(
      "SELECT * FROM thought_candidates WHERE card_id=? AND state='invalidated' AND invalid_reason='deleted' AND card_revision=? ORDER BY span_start, id",
      [card['id'], card['revision']],
    )) {
      final a = c['span_start'] as int, b = c['span_end'] as int;
      if (b > content.length || thoughtTextHash(content.substring(a, b)) != c['text_hash']) continue;
      if ((await s.q("SELECT 1 FROM thought_candidates WHERE card_id=? AND span_start=? AND span_end=? AND state='open'", [card['id'], a, b]))
          .isNotEmpty) {
        continue;
      }
      await s.x(
        "UPDATE thought_candidates SET state='open', invalid_reason=NULL, resolved_utc_ms=NULL, revision=revision+1 WHERE id=?",
        [c['id']],
      );
    }
  }
}
