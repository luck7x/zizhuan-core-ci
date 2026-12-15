// 人物知识层上线后的一次性补做（docs/person-knowledge-plan.md §2、§3）：旧版逐卡识别留下的卡重新认一遍（带人物档案、先分类再判断）；
// 所有有人的日期按新的关系证据重抽（提示词版本进了指纹，标改动即可，排任务仍等那一天认完人）。做过就记下，不再重复。
import '../../../infra/src/db/settings_kv.dart';
import '../../../infra/src/db/store.dart';
import '../network/relations_jobs.dart' show catchUpRelationDays;
import '../projection/card_people_source.dart' show requestLegacyPeople;

const knowledgeLayerSetting = 'knowledge_layer';

Future<void> upgradeKnowledgeLayer(Store s) => s.tx(() async {
      if (await readSetting(s, knowledgeLayerSetting) == '1') return;
      await requestLegacyPeople(s);
      await catchUpRelationDays(s);
      await writeSetting(s, knowledgeLayerSetting, '1');
    });
