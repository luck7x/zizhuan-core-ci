// 卡片协作接口（architecture §2.5 第 1 条）：其它模块对卡片变更的反应由装配按固定顺序注入，卡片模块不认识它们。
// 两段：变更前准备（命令已校验、尚未写卡片）、变更后应用（卡片已写好）。在命令的同一事务里按注入顺序串行执行，任何一步抛错整笔回滚。
// 没有实际改动不通知；识别发布、人工纠正不是卡片变更（§2.5 第 2 条），不走这里。
import '../../infra/src/db/store.dart';

/// [proof]：AI 校对改了正文、或把校对改回去（docs/autobiography-plan.md §7.1）。版本会变，但不是用户编辑：不重新认人；
/// 改掉的就是名字本身，跟着正文走的位置要按位置搬，不能按"那几个字还在"找。
enum CardChangeKind { create, editText, editInputTime, delete, restore, purge, proof }

/// 一次真实的卡片变更。[before] 与 [cardIds] 一一对应（新建时为空）；[after] 在应用阶段前由卡片命令填好（彻底删除时为空）。
class CardChange {
  CardChange(this.kind, this.cardIds, {this.before = const [], this.saveOnly = false});
  final CardChangeKind kind;

  /// 新建时用户选了"先只保存原文"：不自动认人，等用户手动点。
  final bool saveOnly;
  final List<String> cardIds;
  final List<Row> before;
  List<Row> after = const [];
}

abstract class CardCollaborator {
  /// 变更前准备；返回值在 [apply] 时原样交回（例如改正文前收集受影响的事件线）。
  Future<Object?> prepare(CardChange change) async => null;

  Future<void> apply(CardChange change, Object? prepared);
}
