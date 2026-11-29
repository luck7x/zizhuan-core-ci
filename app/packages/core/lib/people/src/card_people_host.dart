// 卡级人物的宿主（docs/people-plan.md S4）：people 的命令要的"当前有效切段下的认人输入"，以及人工层变了之后重建（CardPeopleChanged）。
// 现在由逐卡识别实现、装配注入；people 不引用逐卡识别。第 5 步换观察来源时换实现。
import '../../infra/src/db/store.dart';
import 'projection/person_input.dart';

/// 按段序一一对应：证据键（现在是事件键）、段范围（卡片原文坐标）；[input] 的段序与它们相同。
typedef CardPeopleSource = ({CardPersonInput input, List<String> evidenceKeys, List<(int, int)> segments});

/// 被连带作废的共享人工层行（person_aliases、rejection_rules、user_relations），表名 + 行。
typedef RevokedRow = ({String table, Row row});

abstract interface class CardPeopleHost {
  /// [card] 是 cards 的当前行，调用方已核对版本与识别轮次。
  Future<CardPeopleSource> source(Store s, Row card);

  /// 这张卡的人物人工层变了：重建它的卡级人物结果及下游。
  Future<void> cardChanged(Store s, String cardId);

  /// 本卡的人物覆盖被恢复，并连带作废了 [revoked]：重建本卡、同写法的卡、被连带屏蔽的事实所在的卡，事件线随之重算。
  Future<void> sharedChanged(Store s, String cardId, List<RevokedRow> revoked);
}
