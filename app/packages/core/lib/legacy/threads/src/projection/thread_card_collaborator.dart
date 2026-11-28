// 事件线对卡片变更的反应：变更前收集受影响的事件线（必须在删除卡片 / 事件前，含人工层和历史证据），变更后重算。
// 由原 cards/src/cards.dart 搬来，参数不变；第三段替换事件线时整体删除。
import '../../../../cards/src/card_collaboration.dart';
import '../../../../infra/src/db/store.dart';
import 'threads.dart';

class ThreadsCardCollaborator extends CardCollaborator {
  ThreadsCardCollaborator(this.s);
  final Store s;

  static const _affects = {
    CardChangeKind.editText, CardChangeKind.editInputTime, CardChangeKind.delete, CardChangeKind.restore, CardChangeKind.purge,
  };

  @override
  Future<Object?> prepare(CardChange change) async {
    if (!_affects.contains(change.kind)) return null;
    final threads = <String>{};
    for (final id in change.cardIds) {
      threads.addAll(await threadIdsForCard(s, id));
    }
    return threads;
  }

  @override
  Future<void> apply(CardChange change, Object? prepared) async {
    if (prepared is! Set<String>) return;
    await recomputeThreads(
      s,
      prepared,
      correction: true,
      recordCorrection: change.kind == CardChangeKind.purge,
      restoringCard: change.kind == CardChangeKind.restore,
    );
  }
}
