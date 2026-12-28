// 每天读一遍对卡片变更的反应（2026-12-14，照大事的卡片协作者）：标记那一天要重读（改输入时间跨日的，新旧两天都标）。
// 真正排任务要等那一天认完人（enqueueDayNotes）。彻底删除不标（那张卡记下的随卡片级联删除），自画像里存着的原话一起去掉。
import '../../../cards/src/card_collaboration.dart';
import '../../../infra/src/db/store.dart';
import '../self/self_read.dart' show purgeFromSelf;
import 'notes_jobs.dart';

class NoteCardCollaborator extends CardCollaborator {
  NoteCardCollaborator(this.s);
  final Store s;

  @override
  Future<void> apply(CardChange change, Object? prepared) async {
    switch (change.kind) {
      case CardChangeKind.create || CardChangeKind.restore:
        await markNoteDayDirty(s, change.after.single['record_date'] as String);
      case CardChangeKind.editText || CardChangeKind.delete || CardChangeKind.proof:
        await markNoteDayDirty(s, change.before.single['record_date'] as String);
      case CardChangeKind.editInputTime:
        final from = change.before.single['record_date'] as String, to = change.after.single['record_date'] as String;
        await markNoteDayDirty(s, from);
        if (to != from) await markNoteDayDirty(s, to);
      case CardChangeKind.purge:
        for (final c in change.before) {
          await purgeFromSelf(s, c['id'] as String);
        }
    }
  }
}
