// 全天整理对卡片变更的反应：只在真实改动时标记那一天待整理（新写、改正文、改输入时间的新旧两天、删除、恢复）。
// 重新识别不算改动；彻底删除的卡片已软删除、不在当天指纹里，不标记。由原 cards/src/cards.dart 搬来。
import '../../cards/src/card_collaboration.dart';
import '../../infra/src/db/store.dart';
import 'day_summary_jobs.dart';

class DayCardCollaborator extends CardCollaborator {
  DayCardCollaborator(this.s);
  final Store s;

  @override
  Future<void> apply(CardChange change, Object? prepared) async {
    switch (change.kind) {
      case CardChangeKind.create:
        await markDayDirty(s, change.after.single['record_date'] as String);
      case CardChangeKind.editText || CardChangeKind.delete || CardChangeKind.restore:
        await markDayDirty(s, change.before.single['record_date'] as String);
      case CardChangeKind.editInputTime:
        final from = change.before.single['record_date'] as String, to = change.after.single['record_date'] as String;
        await markDayDirty(s, from);
        if (to != from) await markDayDirty(s, to);
      case CardChangeKind.reanalyze || CardChangeKind.purge:
        break;
    }
  }
}
