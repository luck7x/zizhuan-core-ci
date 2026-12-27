// 人物对卡片变更的反应（docs/extraction-retire-plan.md §7）：要不要认人（代际）、纠正的锚点、删除时待确认过期、恢复时重建。
import '../../base/src/text/text_mapping.dart';
import '../../cards/src/card_collaboration.dart';
import '../../infra/src/db/confirmations.dart';
import '../../infra/src/db/store.dart';
import 'commands/person_overrides.dart';
import 'pipeline/day_people_jobs.dart' show startDayPeople;
import 'projection/card_people_rebuild.dart';
import 'projection/card_people_source.dart';
import 'proof/card_fixes.dart' show carryCardFixes, clearCardFixes;

class PeopleCardCollaborator extends CardCollaborator {
  PeopleCardCollaborator(this.s);
  final Store s;

  @override
  Future<void> apply(CardChange change, Object? prepared) async {
    if (change.kind == CardChangeKind.purge) return; // 随卡片外键级联删除
    final id = change.cardIds.single;
    switch (change.kind) {
      case CardChangeKind.create:
        await requestCardPeople(s, id, paused: change.saveOnly);
      case CardChangeKind.editText:
        final before = change.before.single, after = change.after.single;
        final m = TextMapping(before['content'] as String, after['content'] as String);
        await remapPersonOverrides(s, id, m);
        await clearCardFixes(s, id); // 用户保存的就是新的原话
        await carryCardFixes(s, id, before['revision'] as int, after['revision'] as int, m: m); // 剩下的是改回去过的，记着不再改
        await requestCardPeople(s, id); // 用户的暂停不变：选了"先只保存原文"，改几个字不会把内容发出去
      case CardChangeKind.editInputTime:
        await carryCardFixes(s, id, change.before.single['revision'] as int, change.after.single['revision'] as int); // 正文没变，校对标记跟到新版本
        await requestCardPeople(s, id);
      case CardChangeKind.delete:
        await expireOpenConfirmations(s, id);
      case CardChangeKind.restore:
        // 当前版本认过人：直接重建，过期的待确认会重新打开（原来要求的重新认人照旧有效）；没认过就重新认
        if (!await rebuildCardPeople(s, id)) await requestCardPeople(s, id);
      case CardChangeKind.purge:
        break;
      case CardChangeKind.proof:
        break; // 人物来源、纠正的锚点、校对记录由发起校对的函数在同一事务里写好（proof/respell.dart），不重新认人
    }
  }
}

/// 手动认人（记录页、失败列表）：马上认，不等到期；同时取消用户的暂停。已删除或没有这张卡时返回 false。
/// 旧结果在认完之前照常显示：重建一次，打开的待确认换到新代际，认的期间、认失败了也照样能确认。
/// 这一天已有认人任务在退避时提前到现在（2026-12-12：原来只提出请求，任务还在等几小时后的重试，点了没有任何动静）。
Future<bool> recognizeCardPeople(Store s, String cardId) => s.tx(() async {
      final card = await s.q('SELECT record_date FROM cards WHERE id=? AND deleted_utc_ms IS NULL', [cardId]);
      if (card.isEmpty) return false;
      await requestCardPeople(s, cardId, urgent: true, paused: false);
      await rebuildCardPeople(s, cardId);
      await startDayPeople(s, card.single['record_date'] as String);
      return true;
    });
