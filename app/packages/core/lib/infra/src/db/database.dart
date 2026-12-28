import 'package:drift/drift.dart';

import '../../../time/src/domain/presets.dart';
import 'database.steps.dart';
import 'migrations/card_people_migration.dart';
import 'migrations/drop_threads_migration.dart';
import 'migrations/person_overrides_migration.dart';
import 'migrations/retrieval_migration.dart';
import '../../../time/src/db/big_events_migration.dart';
import '../../../people/src/db/card_people_source_migration.dart';

part 'database.g.dart';

/// 开库协调（architecture §2.5 第 5 条）：开库后、任何读取之前，按装配顺序执行；[hadUpgrade] = 这次打开刚做过迁移。
typedef OnOpen = Future<void> Function(AppDb db, {required bool hadUpgrade});

@DriftDatabase(
  include: {
    'schema.drift',
    'redo.drift',
    '../../../people/src/db/person_profiles.drift',
    '../../../people/src/db/person_suggestions.drift',
    '../../../search/src/db/search.drift',
    '../../../people/src/db/person_resolution.drift',
    '../../../time/src/db/big_events.drift',
    '../../../people/src/db/card_people.drift',
    '../../../people/src/db/card_people_source.drift',
    '../../../day/src/db/day_scenes.drift',
    '../../../cards/src/db/card_images.drift',
    '../../../people/src/db/avatars.drift',
    '../../../people/src/db/person_network.drift',
    '../../../people/src/db/person_chat.drift',
    '../../../people/src/db/card_fixes.drift',
    '../../../people/src/db/self.drift',
    '../../../people/src/db/pair_words.drift',
  },
)
class AppDb extends _$AppDb {
  /// 由装配构造（assembly/assembly.dart 的 assembledDb），开库步骤按装配顺序执行。
  AppDb(super.e, {List<OnOpen> onOpen = const [], int Function()? nowUtcMs})
      : _onOpen = List.unmodifiable(onOpen),
        _nowUtcMs = nowUtcMs ?? (() => DateTime.now().millisecondsSinceEpoch);
  final List<OnOpen> _onOpen;

  /// 升级步骤用的时间（测试可指定：有的步骤按"最近几天"取舍，用真实时间的测试过几天就会失败）。
  final int Function() _nowUtcMs;

  /// 当前 schema 版本；备份恢复与测试引用它，升级时只改这里。
  static const currentSchemaVersion = 30;

  @override
  int get schemaVersion => currentSchemaVersion;

  @override
  MigrationStrategy get migration => MigrationStrategy(
    onCreate: (m) async {
      await m.createAll();
    },
    // 整条升级链是一个事务，drift 每步写的 user_version 也在里面：中途失败或被杀掉就整个回到升级前，下次打开从头再升。
    // drift 自己不包事务；不包的话会留下"写了一半的数据 + 旧版本号"，重跑那一步时撞唯一约束、库打不开。
    // 外键开关在事务里改不了，重建 / 删除表时又必须关着，所以先关；beforeOpen 会打开。
    onUpgrade: (m, from, to) async {
      await customStatement('PRAGMA foreign_keys = OFF');
      await transaction(() => _upgradeSteps(m, from, to));
    },
    // foreign_keys 是连接级设置；按 Drift 文档放在 beforeOpen（迁移时需要临时关闭外键，放这里便于管理）
    beforeOpen: (details) async {
      await customStatement('PRAGMA foreign_keys = ON');
      for (final step in _onOpen) {
        await step(this, hadUpgrade: details.hadUpgrade);
      }
    },
  );

  OnUpgrade get _upgradeSteps => stepByStep(
    from1To2: (m, schema) async {
      await m.createTable(schema.threadResolutionOutputs);
    },
    from2To3: (m, schema) async {
      await m.alterTable(TableMigration(schema.processingJobs));
      await m.createTable(schema.personFields);
      await m.createTable(schema.personGroups);
      await m.createTable(schema.personGroupMembers);
      await m.createIndex(schema.personFieldsPerson);
      await m.createIndex(schema.personGroupsName);
      await m.createIndex(schema.personGroupMembersActive);
      await m.createIndex(schema.personGroupMembersPerson);
      await m.createTable(schema.personFieldSuggestions);
      await m.createTable(schema.groupSuggestions);
      await m.createIndex(schema.personFieldSuggestionsPerson);
      await m.createIndex(schema.groupSuggestionsState);
    },
    from3To4: (m, schema) async {
      await migrateThreadRetrieval(this);
      await m.alterTable(TableMigration(schema.processingJobs));
      await m.alterTable(TableMigration(schema.threadSuggestions));
      await m.deleteTable('embeddings'); // 历史向量不再使用。
      await m.createTable(schema.personResolutionSuggestions);
      await m.createIndex(schema.personResolutionLookup);
      await m.createTable(schema.searchIndex);
      await m.createTable(schema.searchDirty);
      for (final entity in schema.entities.whereType<Trigger>()) {
        await m.createTrigger(entity);
      }
    },
    from4To5: (m, schema) async {
      await m.createTable(schema.timeCategories);
      await m.createTable(schema.timeBlocks);
      for (final i in [schema.timeCategoriesName, schema.timeCategoriesPreset, schema.timeCategoriesTrash,
          schema.timeBlocksRange, schema.timeBlocksCategory, schema.timeBlocksTrash]) {
        await m.createIndex(i);
      }
      await seedTimeCategories(this);
    },
    from5To6: (m, schema) async {
      // 想法（docs/thoughts-plan.md §3）：任务种类加 day_thoughts（重建 processing_jobs，旧任务与租约原样保留），新建四张表
      await m.alterTable(TableMigration(schema.processingJobs));
      for (final t in [schema.thoughtDays, schema.thoughtCandidates, schema.thoughts, schema.thoughtRejections]) {
        await m.createTable(t);
      }
      for (final i in [schema.thoughtCandidatesOpenSpan, schema.thoughtCandidatesInbox, schema.thoughtCandidatesCard,
          schema.thoughtCandidatesDate, schema.thoughtsTimeline, schema.thoughtsOrigin, schema.thoughtsPurge,
          schema.thoughtRejectionsActive]) {
        await m.createIndex(i);
      }
    },
    from6To7: (m, schema) async {
      // 人物（docs/people-plan.md §3）：人物纠正从 user_overrides 原样搬到 people 的 card_person_overrides
      await m.createTable(schema.cardPersonOverrides);
      for (final i in [schema.cardPersonOverridesCard, schema.cardPersonOverridesOrigin]) {
        await m.createIndex(i);
      }
      await movePersonOverridesV7(m.database);
    },
    from7To8: (m, schema) async {
      // 卡级人物结果（docs/people-plan.md S3）：建表，按现有 mentions 原样回填
      await m.createTable(schema.cardPeople);
      for (final i in [schema.cardPeoplePerson, schema.cardPeoplePending, schema.cardPeoplePersonCards, schema.cardPeopleEvidence]) {
        await m.createIndex(i);
      }
      await backfillCardPeopleV8(m.database);
    },
    from8To9: (m, schema) async {
      // 人物出现改读 card_people（docs/day-layer-plan.md D1）：mentions 只剩适配器派生，删表（先删引用它的 mention_spans）
      await m.deleteTable('mention_spans');
      await m.deleteTable('mentions');
    },
    from9To10: (m, schema) async {
      // 全天整理 v2 的条目与人工层（docs/day-layer-plan.md §4.1）：只建表，数据在重新整理时写入
      for (final t in [schema.dayPublishes, schema.dayScenes, schema.daySceneSources, schema.dayScenePeople, schema.daySceneOverrides]) {
        await m.createTable(t);
      }
      for (final i in [schema.dayPublishesDate, schema.dayScenesDate, schema.dayScenesPublish, schema.daySceneSourcesCard,
          schema.daySceneOverridesScene, schema.daySceneOverridesDate, schema.daySceneOverridesOrigin]) {
        await m.createIndex(i);
      }
      for (final t in [schema.daySceneOverridesSameDayInsert, schema.daySceneOverridesSameDayUpdate, schema.dayScenesDateFixed,
          schema.dayScenesPublishSameDayInsert, schema.dayScenesPublishSameDayUpdate]) {
        await m.createTrigger(t);
      }
    },
    from10To11: (m, schema) async {
      // 大事（docs/milestones-plan.md §3，M1）：只建表、加列；旧事件线的迁移在 v11 → v12（M2）
      await m.createTable(schema.bigEvents);
      await m.createIndex(schema.bigEventsName);
      await m.createTable(schema.cardEventLinks);
      await m.createIndex(schema.cardEventLinksEvent);
      await m.addColumn(schema.timeBlocks, schema.timeBlocks.bigEventId);
      await m.createIndex(schema.timeBlocksBigEvent);
    },
    from11To12: (m, schema) async {
      // 旧事件线一对一迁成大事、卡片关联按最终有效结果迁入，并收尾作业 / 待确认 / 设置键 / 搜索项（docs/milestones-plan.md §6、§7.2）
      await migrateThreadsToBigEvents(this, nowUtcMs: _nowUtcMs());
    },
    from12To13: (m, schema) async {
      // 删事件线的六张表；user_overrides、pending_confirmations 只去掉指向 threads 的外键（docs/milestones-plan.md §9）
      await beforeDropThreads(this, nowUtcMs: _nowUtcMs());
      await m.alterTable(TableMigration(schema.userOverrides));
      await m.alterTable(TableMigration(schema.pendingConfirmations));
      for (final t in threadTables) {
        await m.deleteTable(t);
      }
      for (final t in schema.entities.whereType<Trigger>().where((t) => t.entityName.startsWith('search_dirty_'))) {
        await m.createTrigger(t);
      }
    },
    from13To14: (m, schema) async {
      // 按天认人的准备（docs/extraction-retire-plan.md §2 E1）：任务种类加 day_people（重建 processing_jobs，任务与租约原样保留），
      // 新建认人来源与批次、整理等待的表；人物纠正加 segment_local。只加不用，数据在 v14 → v15 转换
      await m.alterTable(TableMigration(schema.processingJobs));
      for (final t in [schema.cardPeopleState, schema.cardPersonRefs, schema.cardPersonOccurrences, schema.cardPersonSegments,
          schema.dayPeopleBatch, schema.daySummaryWaits]) {
        await m.createTable(t);
      }
      await m.createIndex(schema.cardPersonRefsAlias);
      await m.createIndex(schema.dayPeopleBatchCard);
      await m.addColumn(schema.cardPersonOverrides, schema.cardPersonOverrides.segmentLocal);
    },
    from14To15: (m, schema) async {
      // 逐卡识别退役、按天认人接手（docs/extraction-retire-plan.md §4、§5）：先转换旧数据并收尾（要读旧的标识列），再换列、建回搜索触发器
      await migrateCardPeople(this, nowUtcMs: _nowUtcMs());
      await m.alterTable(TableMigration(schema.cardPeople,
          columnTransformer: {schema.cardPeople.observationId: const CustomExpression<String>('run_id')}));
      // 留下的建议都来自卡片当前的观察（migrateCardPeople 已删掉别的），代际就是卡片的当前代际
      await m.alterTable(TableMigration(schema.personResolutionSuggestions, columnTransformer: {
        schema.personResolutionSuggestions.observationId: const CustomExpression<String>('source_run_id'),
        schema.personResolutionSuggestions.generation: const CustomExpression<int>(
            '(SELECT st.generation FROM card_people_state st WHERE st.card_id = person_resolution_suggestions.card_id)'),
      }));
      for (final t in schema.entities.whereType<Trigger>().where((t) => t.entityName.startsWith('search_dirty_'))) {
        await m.createTrigger(t);
      }
    },
    from15To16: (m, schema) async {
      // "我的看法"：标签与评语两张新表（只加，不动已有数据）
      await m.createTable(schema.personTags);
      await m.createTable(schema.personNotes);
      await m.createIndex(schema.personTagsPerson);
      await m.createIndex(schema.personNotesPerson);
    },
    from16To17: (m, schema) async {
      // 旧想法回顾的每日批次（只加表）
      await m.createTable(schema.resurfaceBatches);
      await m.createIndex(schema.resurfaceBatchesThought);
    },
    from17To18: (m, schema) async {
      // 删逐卡识别的旧表与列（docs/extraction-retire-plan.md §8）：v15 起没有代码读写，旧数据已在 v14 → v15 转换。
      // 升级时外键关着（onUpgrade）：先删视图，再按先子后父删表，最后重建去掉旧列 / 旧外键的四张表（索引与触发器随表建回）。
      await customStatement('DROP VIEW IF EXISTS effective_relations');
      for (final t in const ['temporal_resolutions', 'temporal_mentions', 'milestone_people', 'milestones', 'candidate_relations', 'relations',
        'occasion_members', 'occasion_groups', 'events', 'user_overrides', 'fact_identities', 'event_identities', 'run_outputs', 'analysis_runs']) {
        await m.deleteTable(t);
      }
      await m.alterTable(TableMigration(schema.cards));
      await m.alterTable(TableMigration(schema.userRelations));
      await m.alterTable(TableMigration(schema.processingJobs));
      await m.alterTable(TableMigration(schema.apiCalls));
    },
    from18To19: (m, schema) async {
      // 卡片图片（docs/card-images-plan.md §2）：四张新表；cards 允许空文字（只有图片的卡片），任务种类加 caption_images（CHECK 只加不减）
      await m.createTable(schema.images);
      await m.createTable(schema.cardImages);
      await m.createIndex(schema.cardImagesImage);
      await m.createTable(schema.imageCaptions);
      await m.createTable(schema.draftImages);
      await m.alterTable(TableMigration(schema.cards));
      await m.alterTable(TableMigration(schema.processingJobs));
    },
    from19To20: (m, schema) async {
      await m.createTable(schema.avatars); // 头像（人物与"我"）
    },
    from20To21: (m, schema) async {
      // 2026-12-11 用户定：一程山水只做人与事。想法（归"晴耕雨读"）与时间块、分类删掉，数据不迁移；
      // 挂大事从想法任务拆出：event_days 接过每天的改动标记与上次成功的指纹（已挂过的日子不重跑），任务种类加 day_events（CHECK 只加不减）。
      await m.createTable(schema.eventDays);
      await customStatement('INSERT INTO event_days (logical_date, dirty_utc_ms, done_hash, done_utc_ms, prompt_version, model) '
          'SELECT logical_date, dirty_utc_ms, done_hash, done_utc_ms, prompt_version, model FROM thought_days');
      await customStatement("DELETE FROM processing_jobs WHERE kind = 'day_thoughts'");
      for (final t in const ['resurface_batches', 'thought_rejections', 'thoughts', 'thought_candidates', 'thought_days', 'time_blocks', 'time_categories']) {
        await m.deleteTable(t);
      }
      await m.alterTable(TableMigration(schema.processingJobs));
      await customStatement("DELETE FROM settings WHERE name IN ('day_thoughts_model', 'resurface_notify_on', 'resurface_notify_minute', "
          "'time_timer', 'time_category_max_min') OR name GLOB 'day_thoughts_requests:*'");
    },
    from21To22: (m, schema) async {
      // 2026-12-14：人与人之间的关系网（AI 按天从卡片里抽）与 AI 人物画像；任务种类加 day_relations、person_portrait（CHECK 只加不减）。
      await m.createTable(schema.aiRelations);
      for (final i in [schema.aiRelationsDate, schema.aiRelationsA, schema.aiRelationsB]) {
        await m.createIndex(i);
      }
      await m.createTable(schema.relationDays);
      await m.createTable(schema.personPortraits);
      await m.createTable(schema.portraitRevocations);
      await m.createIndex(schema.portraitRevocationsPerson);
      await m.alterTable(TableMigration(schema.processingJobs));
    },
    from22To23: (m, schema) async {
      // 2026-12-15 人物知识层（docs/person-knowledge-plan.md）：认人时模型对到档案里的人（提示列）；关系证据加分类与指代判断；
      // 按对核对的结论表；任务种类加 relation_reconcile（CHECK 只加不减）。
      await m.addColumn(schema.cardPersonRefs, schema.cardPersonRefs.hintPersonId);
      await m.addColumn(schema.aiRelations, schema.aiRelations.category);
      await m.addColumn(schema.aiRelations, schema.aiRelations.resolve);
      await m.createTable(schema.relationBeliefs);
      await m.createIndex(schema.relationBeliefsA);
      await m.createIndex(schema.relationBeliefsB);
      await m.alterTable(TableMigration(schema.processingJobs));
    },
    from23To24: (m, schema) async {
      // 2026-12-15 按对核对每对独立跑几次（docs/person-knowledge-plan.md §4.1）：每次的结论；旧结论没有这一列，按"未投票"处理、照旧显示
      await m.addColumn(schema.relationBeliefs, schema.relationBeliefs.votesJson);
    },
    from24To25: (m, schema) async {
      // 2026-12-19 人物这一轮（docs/person-views-plan.md）：看法带录入时间；认人顺带判断的"他 / 她"和资料线索；和 AI 聊聊 TA。
      await m.addColumn(schema.personNotes, schema.personNotes.inputUtcMs);
      await m.addColumn(schema.personNotes, schema.personNotes.inputTz);
      await m.createTable(schema.cardPronouns);
      await m.createTable(schema.cardPersonProfile);
      await m.createTable(schema.pronounDays);
      await m.createTable(schema.personChats);
      await m.createIndex(schema.personChatsPerson);
      await m.createTable(schema.personChatTurns);
      await m.createIndex(schema.personChatTurnsChat);
      await m.createTable(schema.personChatNotes);
      await m.createIndex(schema.personChatNotesPerson);
      await m.createTable(schema.personChatSummaries);
      await m.createIndex(schema.personChatSummariesChat);
      await m.alterTable(TableMigration(schema.processingJobs)); // 任务种类加 day_pronouns（CHECK 只加不减）
    },
    from25To26: (m, schema) async {
      // 2026-12-27 名字校对（docs/autobiography-plan.md §7.1）：卡片留原话；校对记录；听错过的写法。
      await m.addColumn(schema.cards, schema.cards.heard);
      await m.addColumn(schema.cards, schema.cards.heardRevision);
      await m.createTable(schema.cardFixes);
      await m.createIndex(schema.cardFixesCard);
      await m.createIndex(schema.cardFixesPerson);
      await m.createTable(schema.heardForms);
    },
    from26To27: (m, schema) async {
      // 2026-12-27 他们之间（docs/autobiography-plan.md §7.2）：每天读一遍记下的事、每一对的来龙去脉，换掉关系证据和按对核对；分组加"互相叫什么"。
      // 用户划掉过的证据搬成划掉的记录（同一张卡、同一对人不再写回）；任务种类沿用旧名字，旧版排着的任务指纹对不上，跑到时自己取消。
      await m.createTable(schema.notes);
      for (final i in [schema.notesDate, schema.notesA, schema.notesB]) {
        await m.createIndex(i);
      }
      await m.createTable(schema.pairStories);
      await m.createIndex(schema.pairStoriesA);
      await m.createIndex(schema.pairStoriesB);
      await m.addColumn(schema.personGroups, schema.personGroups.bond);
      await customStatement("INSERT INTO notes (id, logical_date, card_id, about, a_person_id, b_person_id, label, text, how, quote, revoked_utc_ms, created_utc_ms) "
          "SELECT id, logical_date, card_id, 'pair', a_person_id, b_person_id, label, label, 'event', quote, revoked_utc_ms, created_utc_ms FROM ai_relations "
          'WHERE revoked_utc_ms IS NOT NULL AND NOT EXISTS (SELECT 1 FROM people p WHERE p.is_self = 1 AND p.id IN (a_person_id, b_person_id))');
      await m.deleteTable('relation_beliefs');
      await m.deleteTable('ai_relations');
    },
    from27To28: (m, schema) async {
      // 2026-12-27 画像新写法和"我"（docs/autobiography-plan.md §7.3）：自画像每月一版，一路走来的阶段。
      await m.createTable(schema.selfPortraits);
      await m.createTable(schema.chapters);
      await m.createIndex(schema.chaptersFrom);
    },
    from28To29: (m, schema) async {
      // 2026-12-28 由你说了算（docs/control-plan.md）：重新整理的日子；你关于两个人之间说的话；和 AI 聊同路人的对话。
      await m.createTable(schema.redoDays);
      await m.createTable(schema.pairWords);
      await m.createIndex(schema.pairWordsLive);
      await m.createTable(schema.peopleChatTurns);
      await m.createIndex(schema.peopleChatTurnsTime);
    },
    from29To30: (m, schema) async {
      // 2026-12-29 账本（docs/understand-once-plan.md）：记下的事带分量、情绪和怎么知道的；关于"我"的旧记录先当成普通的事，升级后每天重读一遍换掉；
      // 用户答过的"这里的他是谁"。
      await m.alterTable(TableMigration(schema.notes,
          newColumns: [schema.notes.weight, schema.notes.detailJson],
          columnTransformer: {schema.notes.about: const CustomExpression<String>("CASE about WHEN 'me' THEN 'event' ELSE about END")}));
      await m.addColumn(schema.relationDays, schema.relationDays.droppedJson);
      await m.createTable(schema.pronounAnswers);
    },
  );
}

/// 时间块的预设分类（docs/time-blocks-plan §2.1、§3.1）：只给升级链 v4 → v5 用（v21 起时间分类整张表删掉，新建的库不再有）。
Future<void> seedTimeCategories(GeneratedDatabase db) async {
  final now = DateTime.now().millisecondsSinceEpoch;
  for (final (i, p) in timeCategoryPresets.indexed) {
    await db.customStatement(
      'INSERT OR IGNORE INTO time_categories (id, name, color_argb, sort_order, preset_key, created_utc_ms, updated_utc_ms) '
      'VALUES (?, ?, ?, ?, ?, ?, ?)',
      ['tc-${p.key}', p.name, p.argb, i, p.key, now, now],
    );
  }
}
