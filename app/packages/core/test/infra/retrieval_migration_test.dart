// 历史备份升级验收：旧 embed 任务与向量删除，其它历史和冷却期限保留（v4）；升到当前版本时事件线迁成大事、残留作业与冷却随退役收尾（v12，docs/milestones-plan.md §6、§7.2）。
import 'dart:convert';
import 'dart:io';

import 'package:drift/native.dart';
import 'package:test/test.dart';
import 'package:zizhuan_core/base/src/clock.dart';
import 'package:zizhuan_core/base/src/tz.dart';
import 'package:zizhuan_core/infra/src/backup/backup.dart';
import 'package:zizhuan_core/infra/src/db/database.dart';

import '../drift/app_db/generated/schema.dart';
import '../support/sample.dart';
import 'package:zizhuan_core/assembly/assembly.dart';

void main() {
  setUpAll(initTimeZones); // v11 → v12 把旧时刻换成当天日期
  for (final version in [1, 2, 3]) {
    test('v$version备份到v4删除旧任务/向量，唤醒旧等待，保留建议状态/人工归属/历史模型及拒绝期限', () async {
      final dir = Directory.systemTemp.createTempSync('retrieval-migration-');
      addTearDown(() => dir.deleteSync(recursive: true));
      final source = '${dir.path}/old.db',
          backup = '${dir.path}/old.zzbak',
          restore = '${dir.path}/restored.db';
      final old = GeneratedHelper().databaseForVersion(
        NativeDatabase(File(source)),
        version,
      );
      for (final sql
          in sampleSql.split(';\n').where((s) => s.trim().isNotEmpty)) {
        await old.customStatement(sql);
      }
      await old.customStatement(
        "INSERT INTO analysis_runs(id,card_id,card_revision,generation,config_hash,content_sha256,embed_model,outcome,stages_json,started_utc_ms) VALUES ('r','c1',1,1,'h','h','historical-model','done','{}',1)",
      );
      await old.customStatement(
        "UPDATE cards SET current_run_id='r' WHERE id='c1'",
      );
      await old.customStatement(
        "INSERT INTO event_identities VALUES ('e','c1',1,0,7,'晚上跟小张吃饭','','','active',1)",
      );
      await old.customStatement(
        "INSERT INTO events(event_key,card_id,source_revision,source_run_id,ordinal,span_start,span_end,summary,tense,occurs_precision,occurs_status,occurs_source,sort_utc_ms) VALUES ('e','c1',1,'r',0,0,7,'朋友聚餐','past','unknown','none','default_input',1)",
      );
      await old.customStatement(
        "INSERT INTO threads(id,title,status,created_utc_ms) VALUES ('t','朋友聚餐','active',1)",
      );
      await old.customStatement(
        "INSERT INTO thread_event_links(id,thread_id,event_key,state,via) VALUES ('l','t','e','linked','manual')",
      );
      await old.customStatement(
        "INSERT INTO thread_suggestions VALUES ('suggest','signature','聚餐','[\"e\"]','[\"c1\"]',x'0000803f','rejected',1)",
      );
      await old.customStatement(
        "INSERT INTO embeddings VALUES ('event','e','historical-model',1,x'0000803f','hash')",
      );
      await old.customStatement(
        "INSERT INTO processing_jobs(id,kind,subject_id,idempotency_key,state,created_utc_ms,last_error_class) VALUES ('old-vector','embed','c1','old-vector','queued',1,NULL),('waiting','resolve_threads','c1','waiting','waiting_dependency',1,'embeddings')",
      );
      await old.customStatement(
        "INSERT INTO settings VALUES ('embed_requests:2026-11-19','999')",
      );
      final args = jsonEncode({
        'suggestionId': 'suggest',
        'newThreadCooldown': {
          'events': ['e'],
          'cards': ['c1'],
          'centroid': 'AACAPw==',
        },
      });
      await old.customStatement(
        "INSERT INTO command_log(id,kind,args_json,created_utc_ms) VALUES ('reject','rejectSuggestion',?,1)",
        [args],
      );
      await old.customStatement(
        "INSERT INTO rejection_rules(id,kind,rule_key,origin_command_id,rejected_utc_ms,expires_utc_ms) VALUES ('rule','new_thread','old-rule','reject',1,2592000001)",
      );
      await old.close();
      createBackup(
        dbPath: source,
        outPath: backup,
        tmpDir: dir.path,
        nowUtcMs: 2,
      );
      prepareRestore(
        backupPath: backup,
        restoreDbPath: restore,
        currentSchemaVersion: AppDb.currentSchemaVersion,
      );
      final db = assembledDb(NativeDatabase(File(restore)));
      final s = assembledStore(db, FakeClock(100));
      try {
        expect(
          await s.q("SELECT name FROM sqlite_master WHERE name='embeddings'"),
          isEmpty,
        );
        expect(
          await s.q("SELECT * FROM processing_jobs WHERE kind='embed'"),
          isEmpty,
        );
        expect(
          await s.q(
            "SELECT * FROM settings WHERE name GLOB 'embed_requests:*'",
          ),
          isEmpty,
        );
        // v4 把等嵌入的归属任务唤醒，v12 随事件线退役取消
        expect(
          (await s.q(
            "SELECT state,last_error_class,lease_token FROM processing_jobs WHERE id='waiting'",
          )).single,
          {'state': 'cancelled', 'last_error_class': 'threads_retired', 'lease_token': null},
        );
        expect(
          (await s.q("SELECT state FROM thread_suggestions WHERE id='suggest'"))
              .single['state'],
          'rejected',
        );
        expect(
          (await s.q("SELECT via FROM thread_event_links WHERE id='l'"))
              .single['via'],
          'manual',
        );
        expect(
          (await s.q("SELECT embed_model FROM analysis_runs WHERE id='r'"))
              .single['embed_model'],
          'historical-model',
        );
        expect(
          (await s.q(
            "SELECT expires_utc_ms FROM rejection_rules WHERE id='rule'",
          )).single['expires_utc_ms'],
          2592000001,
        );
        // v4 写下的建议冷却在 v12 随事件线退役删除
        expect(await s.q("SELECT 1 FROM settings WHERE name GLOB 'thread_cooldown_matches:*' OR name GLOB 'suggestion_keywords:*'"), isEmpty);
        // 事件线 → 大事：名字、状态、开始日与卡片关联
        final event = (await s.q("SELECT * FROM big_events WHERE legacy_thread_id='t'")).single;
        expect([event['name'], event['status'], event['deleted_utc_ms']], ['朋友聚餐', 'active', null]);
        expect([for (final r in await s.q('SELECT card_id,source,state,basis_card_revision FROM card_event_links WHERE big_event_id=?', [event['id']])) r],
            [{'card_id': 'c1', 'source': 'migrated', 'state': 'linked', 'basis_card_revision': 1}]);
      } finally {
        await db.close();
      }
    });
  }
}
