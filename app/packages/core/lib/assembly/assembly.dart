// 一个数据库实例的装配（architecture §2.5 第 4、5 条）：开库步骤、提交前钩子、卡片协作者的固定顺序。App 与测试用同一个装配，不靠全局隐式登记。
// 顺序：人物（要不要认人、纠正的锚点、恢复时重建）→ 全天整理（标记待整理）→ 想法（标记、候选跟着卡片走）。
import 'package:drift/drift.dart' show QueryExecutor;

import '../base/src/clock.dart';
import '../base/src/ids.dart';
import '../cards/src/card_collaboration.dart';
import '../cards/src/cards.dart';
import '../cards/src/ai/image_caption_model.dart';
import '../cards/src/jobs/image_caption_runner.dart';
import '../day/src/day_card_collaborator.dart';
import '../day/src/day_summary_jobs.dart' show dayPeopleSettled, markDayDirty;
import '../day/src/scenes/scene_read.dart' show readSharedScenes;
import '../infra/src/db/database.dart';
import '../infra/src/db/store.dart';
import '../infra/src/jobs/service_pause.dart';
import '../search/src/search_index_store.dart';
import '../thoughts/src/thought_card_collaborator.dart';
import '../people/src/commands/people.dart';
import '../people/src/commands/person_corrections.dart';
import '../people/src/ai/day_people_model.dart';
import '../people/src/people_card_collaborator.dart';
import '../people/src/pipeline/day_people_jobs.dart' show dayPeopleKind;
import '../people/src/pipeline/day_people_runner.dart';
import '../people/src/pipeline/group_suggestions.dart' show SharedMoments;
import '../people/src/projection/card_people_source.dart' show clearServiceFailures;
import '../thoughts/src/ai/day_thoughts_model.dart';
import '../thoughts/src/jobs/day_thoughts_runner.dart';
import '../time/src/commands/big_events.dart' show applyAiCardLinks;
import '../time/src/read/big_events.dart' show activeBigEventsForAi, bigEventsOfCards;

/// 装配好的数据库：开库时先准备搜索索引——旧库升级 / 切分规则变化才全量重建，正常开库只补处理持久化脏队列。
AppDb assembledDb(QueryExecutor e, {Clock clock = const SystemClock()}) => AppDb(e, onOpen: [_openSearch], nowUtcMs: clock.nowUtcMs);

Future<void> _openSearch(AppDb db, {required bool hadUpgrade}) =>
    db.transaction(() => ensureSearchIndex(db, forceRebuild: hadUpgrade));

/// 依赖识别服务（模型密钥）的后台任务种类：服务恢复（保存密钥、充值后"继续"）时把因凭据等依赖的放回队列。
const modelServiceKinds = ['person_info', 'day_summary', 'day_thoughts', dayPeopleKind, captionImagesKind];

/// 恢复识别服务：去掉暂停标记，唤醒等凭据的任务；因服务错误停下的认人重新排（认人失败满 3 次的不动）。用户暂停的卡不受影响。
Future<void> resumeModelService(Store s) => s.tx(() async {
      await clearServicePause(s);
      await wakeCredentialWaits(s, modelServiceKinds);
      await clearServiceFailures(s);
    });

/// 装配好的数据库入口：最外层事务提交前刷新搜索的增量索引（脏队列由 SQL 触发器登记）。
Store assembledStore(AppDb db, Clock clock, {IdGen? newId}) =>
    Store(db, clock, newId: newId, beforeCommit: [refreshSearchIndex]);

List<CardCollaborator> cardCollaborators(Store s) =>
    [PeopleCardCollaborator(s), DayCardCollaborator(s), ThoughtCardCollaborator(s)];

/// 装配好的卡片命令。
CardCommands cardCommands(Store s) => CardCommands(s, collaborators: cardCollaborators(s));

/// 分组起名的候选名：这些卡挂着的未删大事名（people 的 CardTitles，由这里接 time）。
Future<List<String>> groupCardTitles(Store s, Set<String> cardIds) async =>
    {for (final list in (await bigEventsOfCards(s, cardIds)).values) for (final e in list) e.name}.toList();

/// 分组建议的证据：全天整理里一起参与的时间线条目（people 不直接依赖 day）。
const SharedMoments groupMoments = readSharedScenes;

/// 装配好的按天认人执行者：每个任务结束时，在同一个事务里通知正在等它的全天整理。
DayPeopleRunner dayPeopleRunner(Store s, DayPeopleModel? model) => DayPeopleRunner(s, model, onSettled: dayPeopleSettled);

/// 想法任务顺带把卡片挂到进行中的大事上（ai-roles §6.3、§8.3）：大事的读取与挂卡规则来自时间模块。
DayThoughtsRunner dayThoughtsRunner(Store s, DayThoughtsModel? model) =>
    DayThoughtsRunner(s, model, events: activeBigEventsForAi, applyLinks: applyAiCardLinks);

/// 看图任务：说明写好后，用到这些图的卡片那一天的全天整理、想法任务标待重跑（说明进了输入与指纹），卡片重新进搜索（card-images-plan §4）。
ImageCaptionRunner imageCaptionRunner(Store s, ImageCaptionModel? model) => ImageCaptionRunner(s, model, onCaptioned: _captioned);

Future<void> _captioned(Store s, List<({String id, String date})> cards) async {
  for (final date in {for (final c in cards) c.date}) {
    await markDayDirty(s, date);
    await markThoughtDayDirty(s, date);
  }
  await markCardsForSearch(s, [for (final c in cards) c.id]);
}

/// 装配好的人物命令（确认、资料、建议）。
PeopleCommands peopleCommands(Store s) => PeopleCommands(s);

/// 装配好的人物纠正命令（改提及、补人、恢复）。
PersonCorrectionCommands personCorrections(Store s) => PersonCorrectionCommands(s);
