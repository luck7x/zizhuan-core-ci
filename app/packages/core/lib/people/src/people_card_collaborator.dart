// 人物对卡片变更的反应（docs/people-plan.md S2）：改正文时人物纠正的锚点跟着搬。装配里排在最前（恢复卡片时逐卡识别会重建投影，要读到搬好的纠正）。
import '../../base/src/text/text_mapping.dart';
import '../../cards/src/card_collaboration.dart';
import '../../infra/src/db/store.dart';
import 'commands/person_overrides.dart';

class PeopleCardCollaborator extends CardCollaborator {
  PeopleCardCollaborator(this.s);
  final Store s;

  @override
  Future<void> apply(CardChange change, Object? prepared) async {
    if (change.kind != CardChangeKind.editText) return;
    await remapPersonOverrides(s, change.cardIds.single,
        TextMapping(change.before.single['content'] as String, change.after.single['content'] as String));
  }
}
