import 'package:drift/drift.dart' hide isNotNull;
import 'package:drift_dev/api/migrations_native.dart';
import 'package:drift/native.dart';
import 'package:test/test.dart';
import 'package:zizhuan_core/assembly/assembly.dart';

import 'generated_migrations/schema.dart';
import 'generated_migrations/schema_v1.dart' as v1;

Future<Map<String, String>> _schema(GeneratedDatabase db) async {
  final rows = await db
      .customSelect(
        "SELECT type, name, sql FROM sqlite_schema "
        "WHERE name NOT LIKE 'sqlite_%' ORDER BY type, name",
      )
      .get();
  return {
    for (final row in rows)
      '${row.data['type']}:${row.data['name']}': '${row.data['sql'] ?? ''}',
  };
}

void main() {
  late SchemaVerifier verifier;

  setUpAll(() {
    driftRuntimeOptions.dontWarnAboutMultipleDatabases = true;
    verifier = SchemaVerifier(GeneratedHelper());
  });

  tearDownAll(() {
    driftRuntimeOptions.dontWarnAboutMultipleDatabases = false;
  });

  test(
    'current schema preserves frozen v1 objects and adds the explicit v2/v3/FTS5/people/big-event objects',
    () async {
      final frozenDb = v1.DatabaseAtV1(await verifier.startAt(1));
      final currentDb = assembledDb(NativeDatabase.memory());
      try {
        final current = await _schema(currentDb),
            frozen = await _schema(frozenDb);
        frozen.remove('table:embeddings');
        for (final name in ['table:mentions', 'index:mentions_event_person', 'index:mentions_event_pending', 'index:mentions_person', 'table:mention_spans']) {
          expect(frozen.remove(name), isNotNull, reason: name); // v9：人物出现改读 card_people
        }
        for (final name in ['table:threads', 'table:thread_aliases', 'index:thread_aliases_norm', 'table:thread_status_history',
            'index:thread_status_history_t', 'table:thread_event_links', 'index:thread_event_links_event', 'index:one_linked_thread',
            'table:thread_suggestions']) {
          expect(frozen.remove(name), isNotNull, reason: name); // v13：事件线由大事取代
        }
        for (final name in ['table:user_overrides', 'table:pending_confirmations']) {
          final reference = RegExp(r'\s*REFERENCES\s+"?threads"?\s*\(\s*"?id"?\s*\)', caseSensitive: false);
          expect(reference.allMatches(frozen[name]!), hasLength(1), reason: name);
          frozen[name] = frozen[name]!.replaceFirst(reference, ''); // v13：只去掉外键，列与历史行保留
        }
        final jobs = current['table:processing_jobs']!;
        expect(jobs, contains("'person_info'"));
        current['table:processing_jobs'] = jobs
            .replaceFirst(RegExp(r",\s*'person_info'"), '')
            .replaceFirst(RegExp(r",\s*'resolve_people'"), '')
            .replaceFirst(RegExp(r",\s*'day_thoughts'"), '') // v6：想法任务
            .replaceFirst(RegExp(r",\s*'day_people'"), '') // v14：按天认人
            .replaceFirst(RegExp(r",\s*'day_events'"), '') // v21：挂大事任务（从想法任务拆出）
            .replaceFirst(RegExp(r",\s*'day_relations'"), '') // v22：人际关系与画像
            .replaceFirst(RegExp(r",\s*'person_portrait'"), '')
            .replaceFirst(RegExp(r",\s*'relation_reconcile'"), '') // v23：按对核对
            .replaceFirst(RegExp(r",\s*'day_pronouns'"), '') // v25：他 / 她和资料线索
            .replaceFirst("'day_summary',", "'day_summary', 'embed',");
        for (final name in [
          'table:person_resolution_suggestions',
          'index:person_resolution_lookup',
          'table:person_fields',
          'table:person_groups',
          'table:person_group_members',
          'index:person_fields_person',
          'table:person_tags', // v16：我的看法
          'table:person_notes',
          'index:person_tags_person',
          'index:person_notes_person',
          'index:person_groups_name',
          'index:person_group_members_active',
          'index:person_group_members_person',
          'table:person_field_suggestions',
          'table:group_suggestions',
          'index:person_field_suggestions_person',
          'index:group_suggestions_state',
          'table:event_days', // v21：挂大事任务（时间块 v5、想法 v6 在 v21 删掉）
          'table:card_person_overrides', // v7：人物纠正搬到 people
          'index:card_person_overrides_card',
          'index:card_person_overrides_origin',
          'table:card_people', // v8：卡级人物结果
          'index:card_people_person',
          'index:card_people_pending',
          'index:card_people_person_cards',
          'index:card_people_evidence',
          'table:day_publishes', // v10：全天整理 v2 条目与人工层
          'index:day_publishes_date',
          'table:day_scenes',
          'index:day_scenes_date',
          'index:day_scenes_publish',
          'table:day_scene_sources',
          'index:day_scene_sources_card',
          'table:day_scene_people',
          'table:day_scene_overrides',
          'index:day_scene_overrides_scene',
          'index:day_scene_overrides_date',
          'index:day_scene_overrides_origin',
          'trigger:day_scene_overrides_same_day_insert',
          'trigger:day_scene_overrides_same_day_update',
          'trigger:day_scenes_date_fixed',
          'trigger:day_scenes_publish_same_day_insert',
          'trigger:day_scenes_publish_same_day_update',
          'table:big_events', // v11：大事
          'index:big_events_name',
          'table:card_event_links',
          'index:card_event_links_event',
          'table:card_people_state', // v14：按天认人的来源与批次、整理等认人的起点
          'table:card_person_refs',
          'index:card_person_refs_alias',
          'table:card_person_occurrences',
          'table:card_person_segments',
          'table:day_people_batch',
          'index:day_people_batch_card',
          'table:day_summary_waits',
          'table:images', // v19：卡片图片
          'table:card_images',
          'index:card_images_image',
          'table:image_captions',
          'table:draft_images',
          'table:avatars', // v20：头像
          'table:notes', // v27：每天读一遍记下的事、每一对的来龙去脉（换掉 v22、v23 的关系证据与核对）
          'index:notes_date',
          'index:notes_a',
          'index:notes_b',
          'table:pair_stories',
          'index:pair_stories_a',
          'index:pair_stories_b',
          'table:relation_days', // v22：每天读一遍的进度；AI 画像
          'table:person_portraits',
          'table:portrait_revocations',
          'index:portrait_revocations_person',
          'table:card_pronouns', // v25：他 / 她、资料线索与进度；和 AI 聊聊 TA（docs/person-views-plan.md）
          'table:card_person_profile',
          'table:pronoun_days',
          'table:person_chats',
          'index:person_chats_person',
          'table:person_chat_turns',
          'index:person_chat_turns_chat',
          'table:person_chat_notes',
          'index:person_chat_notes_person',
          'table:person_chat_summaries',
          'index:person_chat_summaries_chat',
          'table:card_fixes', // v26：名字校对（docs/autobiography-plan.md §7.1）
          'index:card_fixes_card',
          'index:card_fixes_person',
          'table:heard_forms',
          'table:self_portraits', // v28：自画像、一路走来（docs/autobiography-plan.md §7.3）
          'table:chapters',
          'index:chapters_from',
          'table:redo_days', // v29：由你说了算（docs/control-plan.md）
          'table:pair_words',
          'index:pair_words_live',
          'table:people_chat_turns',
          'index:people_chat_turns_time',
          'table:pronoun_answers', // v30：你说的"这里的他是谁"（docs/understand-once-plan.md）
        ]) {
          expect(current.remove(name), isNotNull, reason: name);
        }
        for (final name
            in current.keys
                .where(
                  (k) =>
                      k.startsWith('table:search_index') ||
                      k == 'table:search_dirty' ||
                      k.startsWith('trigger:search_dirty_'),
                )
                .toList()) {
          current.remove(name);
        }
        // v18：删逐卡识别的旧表（索引随表删）与视图；四张保留表重建过（去掉旧列 / 旧外键），列由 schema_test 的 DDL 比较与迁移校验核对
        for (final t in const ['event_identities', 'fact_identities', 'analysis_runs', 'run_outputs', 'user_overrides', 'events', 'temporal_mentions',
          'temporal_resolutions', 'milestones', 'milestone_people', 'relations', 'candidate_relations', 'occasion_groups', 'occasion_members']) {
          expect(frozen.remove('table:$t'), isNotNull, reason: t);
          frozen.removeWhere((k, v) => k.startsWith('index:') && RegExp('ON "?$t"? \\(').hasMatch(v));
        }
        expect(frozen.remove('view:effective_relations'), isNotNull);
        for (final t in const ['cards', 'user_relations', 'processing_jobs', 'api_calls']) {
          expect(frozen.remove('table:$t'), isNotNull, reason: t);
          expect(current.remove('table:$t'), isNotNull, reason: t);
        }
        expect(current, frozen);
      } finally {
        await frozenDb.close();
        await currentDb.close();
      }
    },
  );
}
