// 全天整理对卡片变更的反应：只在真实改动时标记那一天待整理（新写、改正文、改输入时间的新旧两天、删除、恢复）。
// 重新认人不是卡片变更；彻底删除的卡片已软删除、不在当天指纹里，不标记。由原 cards/src/cards.dart 搬来。
// 全天整理 v2 的条目同时跟着变（day-layer-plan §4.5）：改正文搬来源与锚点，改到别的日子标失效，彻底删除清锚点原文。
import '../../cards/src/card_collaboration.dart';
import '../../infra/src/db/store.dart';
import 'day_summary_jobs.dart';
import 'scenes/scene_lifecycle.dart';

class DayCardCollaborator extends CardCollaborator {
  DayCardCollaborator(this.s);
  final Store s;

  @override
  Future<void> apply(CardChange change, Object? prepared) async {
    switch (change.kind) {
      case CardChangeKind.create:
        await markDayDirty(s, change.after.single['record_date'] as String);
      case CardChangeKind.editText:
        final before = change.before.single, after = change.after.single;
        await markDayDirty(s, before['record_date'] as String);
        await remapDayScenesForEdit(s, before['id'] as String, oldText: before['content'] as String, newText: after['content'] as String,
            oldRevision: before['revision'] as int, newRevision: after['revision'] as int);
      case CardChangeKind.proof:
        // AI 改对了名字：和改正文一样要重新整理，但条目的来源和你改过的条目按位置跟过去，不因为那几个字变了就失效
        final before = change.before.single, after = change.after.single;
        await markDayDirty(s, before['record_date'] as String);
        await remapDayScenesForEdit(s, before['id'] as String, oldText: before['content'] as String, newText: after['content'] as String,
            oldRevision: before['revision'] as int, newRevision: after['revision'] as int, byPosition: true);
      case CardChangeKind.delete || CardChangeKind.restore:
        await markDayDirty(s, change.before.single['record_date'] as String);
      case CardChangeKind.editInputTime:
        final from = change.before.single['record_date'] as String, to = change.after.single['record_date'] as String;
        await markDayDirty(s, from);
        final was = change.before.single, now = change.after.single;
        if (to != from) {
          await markDayDirty(s, to);
          await staleDayScenesForMove(s, was['id'] as String, from);
        } else {
          // 同一天：正文没变、版本 +1，来源与锚点原样跟到新版本（只标待整理，不算失效）
          await remapDayScenesForEdit(s, was['id'] as String, oldText: was['content'] as String, newText: now['content'] as String,
              oldRevision: was['revision'] as int, newRevision: now['revision'] as int);
        }
      case CardChangeKind.purge:
        for (final id in change.cardIds) {
          await forgetCardInDayScenes(s, id);
        }
    }
  }
}
