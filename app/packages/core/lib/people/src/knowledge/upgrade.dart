// 人物知识层上线后的一次性补做（docs/person-knowledge-plan.md §2、§3）：旧版逐卡识别留下的卡重新认一遍（带人物档案、先分类再判断）；
// 所有有字的日子重读一遍（提示词版本进了指纹，标改动即可，排任务仍等那一天认完人）。做过就记下，不再重复。
import '../../../infra/src/db/settings_kv.dart';
import '../../../infra/src/db/store.dart';
import '../network/notes_jobs.dart' show catchUpNoteDays, noteDaysLeft;
import '../portrait/portrait_jobs.dart' show enqueuePortraits, enqueueSelfPortrait;
import '../projection/card_people_source.dart' show requestAllPeople, requestLegacyPeople;
import '../proof/respell.dart' show nameProofSinceSetting;
import '../pipeline/person_info_runner.dart' show resetPersonInfoSeenWithoutDefaults;
import '../pronouns/pronoun_jobs.dart' show catchUpPronounDays;

const knowledgeLayerSetting = 'knowledge_layer', personViewsSetting = 'person_views', betweenPeopleSetting = 'between_people', newPortraitSetting = 'new_portrait';

Future<void> upgradeKnowledgeLayer(Store s) => s.tx(() async {
      if (await readSetting(s, knowledgeLayerSetting) == '1') return;
      await requestLegacyPeople(s);
      await catchUpNoteDays(s);
      await writeSetting(s, knowledgeLayerSetting, '1');
    });

/// 0.6.0（docs/person-views-plan.md §2、§3）的一次性补做：有代词或认出了人的日期都看一遍"他 / 她"和资料线索；
/// 还没填性别或关系的人，人物资料建议从头再看一遍（提示词 v2 会建议性别、关系），每天的额度照旧。
Future<void> upgradePersonViews(Store s) => s.tx(() async {
      if (await readSetting(s, personViewsSetting) == '1') return;
      await catchUpPronounDays(s);
      await resetPersonInfoSeenWithoutDefaults(s);
      await writeSetting(s, personViewsSetting, '1');
    });

/// 0.7.0 名字校对（docs/autobiography-plan.md §7.1 A7）：记下上线的时刻，写过的卡全部重读一遍。这之前写的卡只提议、不改正文，等用户过目。
Future<void> upgradeNameProof(Store s) => s.tx(() async {
      if (await readSetting(s, nameProofSinceSetting) != null) return;
      await writeSetting(s, nameProofSinceSetting, '${s.now}');
      await requestAllPeople(s);
    });

/// 0.8.0 他们之间（docs/autobiography-plan.md §7.2 N7）：有字的日子全部重读一遍。
Future<void> upgradeBetweenPeople(Store s) => s.tx(() async {
      if (await readSetting(s, betweenPeopleSetting) == '1') return;
      await catchUpNoteDays(s);
      await writeSetting(s, betweenPeopleSetting, '1');
    });

/// 0.9.0 画像新写法和"我"（docs/autobiography-plan.md §7.3）：有字的日子读完以后（条目齐了）排自画像，再把旧写法的人物画像全部排上重写。
/// 还有日子没读完时先不做，下次再看。返回做了没有。
Future<bool> upgradeNewPortrait(Store s, {required String tzName}) async {
  if (await readSetting(s, newPortraitSetting) == '1') return true;
  if (await noteDaysLeft(s) > 0) return false;
  await enqueueSelfPortrait(s, tzName: tzName, force: false);
  await enqueuePortraits(s, tzName: tzName, force: false);
  await writeSetting(s, newPortraitSetting, '1');
  return true;
}
