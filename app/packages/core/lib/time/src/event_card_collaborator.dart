// 大事对卡片变更的反应（2026-12-11 从想法的卡片协作者拆出）：标记那一天要重新挂大事（改输入时间跨日的，新旧两天都标）。
// 重新识别、彻底删除不标（彻底删除时挂卡随卡片级联删除）。
import '../../cards/src/card_collaboration.dart';
import '../../infra/src/db/store.dart';
import 'jobs/day_events_jobs.dart';

class EventCardCollaborator extends CardCollaborator {
  EventCardCollaborator(this.s);
  final Store s;

  @override
  Future<void> apply(CardChange change, Object? prepared) async {
    switch (change.kind) {
      case CardChangeKind.create || CardChangeKind.restore:
        await markEventDayDirty(s, change.after.single['record_date'] as String);
      case CardChangeKind.editText || CardChangeKind.delete || CardChangeKind.proof:
        await markEventDayDirty(s, change.before.single['record_date'] as String);
      case CardChangeKind.editInputTime:
        final from = change.before.single['record_date'] as String, to = change.after.single['record_date'] as String;
        await markEventDayDirty(s, from);
        if (to != from) await markEventDayDirty(s, to);
      case CardChangeKind.purge:
        break;
    }
  }
}
