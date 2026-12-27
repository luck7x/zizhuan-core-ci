// 关系抽取对卡片变更的反应（2026-12-14，照大事的卡片协作者）：标记那一天要重新抽关系（改输入时间跨日的，新旧两天都标）。
// 真正排任务要等那一天认完人（enqueueDayRelations）。彻底删除不标（那张卡抽的边随卡片级联删除）。
import '../../../cards/src/card_collaboration.dart';
import '../../../infra/src/db/store.dart';
import 'relations_jobs.dart';

class RelationCardCollaborator extends CardCollaborator {
  RelationCardCollaborator(this.s);
  final Store s;

  @override
  Future<void> apply(CardChange change, Object? prepared) async {
    switch (change.kind) {
      case CardChangeKind.create || CardChangeKind.restore:
        await markRelationDayDirty(s, change.after.single['record_date'] as String);
      case CardChangeKind.editText || CardChangeKind.delete || CardChangeKind.proof:
        await markRelationDayDirty(s, change.before.single['record_date'] as String);
      case CardChangeKind.editInputTime:
        final from = change.before.single['record_date'] as String, to = change.after.single['record_date'] as String;
        await markRelationDayDirty(s, from);
        if (to != from) await markRelationDayDirty(s, to);
      case CardChangeKind.purge:
        break;
    }
  }
}
