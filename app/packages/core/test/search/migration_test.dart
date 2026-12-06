import 'dart:io';

import 'package:drift/drift.dart';
import 'package:drift/native.dart';
import 'package:drift_dev/api/migrations_native.dart';
import 'package:test/test.dart';
import 'package:timezone/data/latest.dart' as tzdata;
import 'package:zizhuan_core/base/src/clock.dart';
import 'package:zizhuan_core/infra/src/backup/backup.dart';
import 'package:zizhuan_core/infra/src/db/database.dart';
import 'package:zizhuan_core/search/src/search.dart';
import 'package:zizhuan_core/time/src/read/big_events.dart' show searchBigEvents;

import '../support/v18_drop.dart';
import '../support/sample.dart';
import '../drift/app_db/generated/schema.dart';
import 'package:zizhuan_core/assembly/assembly.dart';

const _extra = [
  "INSERT INTO analysis_runs(id,card_id,card_revision,generation,config_hash,content_sha256,outcome,stages_json,started_utc_ms) VALUES ('r','c1',1,1,'h','h','done','{}',1)",
  "UPDATE cards SET current_run_id='r',projection_revision=1 WHERE id='c1'",
  "INSERT INTO event_identities VALUES ('e','c1',1,0,8,'晚上跟小张吃饭','','','active',1)",
  "INSERT INTO events(event_key,card_id,source_revision,source_run_id,ordinal,span_start,span_end,summary,tense,occurs_precision,occurs_status,occurs_source,sort_utc_ms) VALUES ('e','c1',1,'r',0,0,8,'共享晚餐','past','unknown','none','default_input',1)",
  "INSERT INTO threads(id,title,status,created_utc_ms) VALUES ('t','社区活动','active',1)",
  "INSERT INTO thread_aliases VALUES ('ta','t','邻里相聚','邻里相聚',1)",
  "INSERT INTO thread_event_links(id,thread_id,event_key,state,via) VALUES ('l','t','e','linked','manual')",
];

Future<Map<String, List<Map<String, Object?>>>> _sourceRows(
  GeneratedDatabase db,
) async {
  final rows = <String, List<Map<String, Object?>>>{};
  for (final table
      in await db
          .customSelect(
            "SELECT name FROM sqlite_master WHERE type='table' AND name NOT LIKE 'sqlite_%' AND name<>'embeddings' "
            "AND name NOT GLOB 'search_index*' AND name NOT IN ('mentions','mention_spans') AND name<>'threads' AND name NOT GLOB 'thread_*' ORDER BY name", // v9、v13 删除，见 drift 迁移测试
          )
          .get()) {
    final name = table.data['name'] as String;
    rows[name] =
        (await db
                .customSelect(
                  name == 'settings'
                      ? "SELECT * FROM settings WHERE name<>'search_index_version' ORDER BY rowid"
                      : 'SELECT * FROM "$name" ORDER BY rowid',
                )
                .get())
            .map((r) => r.data)
            .toList();
  }
  return rows;
}

void main() {
  late Directory temp;
  setUpAll(tzdata.initializeTimeZones);
  setUpAll(() => driftRuntimeOptions.dontWarnAboutMultipleDatabases = true);
  tearDownAll(() => driftRuntimeOptions.dontWarnAboutMultipleDatabases = false);
  setUp(() => temp = Directory.systemTemp.createTempSync('fts-migration-'));
  tearDown(() => temp.deleteSync(recursive: true));

  for (final version in [1, 2, 3]) {
    test('v$version → v4 结构验证及旧备份恢复：源数据逐行保留，卡片和人物可搜、事件线迁成可搜的大事', () async {
      final verifier = SchemaVerifier(GeneratedHelper());
      final schema = await verifier.schemaAt(version);
      final migrated = assembledDb(schema.newConnection());
      try {
        await verifier.migrateAndValidate(migrated, 4);
      } finally {
        await migrated.close();
      }
      final legacyPath = '${temp.path}/legacy.db',
          backupPath = '${temp.path}/old.zzbak',
          restoredPath = '${temp.path}/restored.db';
      final legacy = GeneratedHelper().databaseForVersion(
        NativeDatabase(File(legacyPath)),
        version,
      );
      late Map<String, List<Map<String, Object?>>> before;
      try {
        for (final statement
            in legacySampleSql.split(';\n').where((s) => s.trim().isNotEmpty)) {
          await legacy.customStatement(statement);
        }
        for (final statement in _extra) {
          await legacy.customStatement(statement);
        }
        before = await _sourceRows(legacy);
      } finally {
        await legacy.close();
      }
      createBackup(
        dbPath: legacyPath,
        outPath: backupPath,
        tmpDir: temp.path,
        nowUtcMs: 10,
      );
      prepareRestore(
        backupPath: backupPath,
        restoreDbPath: restoredPath,
        currentSchemaVersion: AppDb.currentSchemaVersion,
      );
      final db = assembledDb(NativeDatabase(File(restoredPath)));
      final s = assembledStore(db, FakeClock(100));
      try {
        final after = await _sourceRows(db);
        // v15 取消没做完的逐卡识别任务（extraction-retire-plan §5.4），其余旧表逐行不变
        expect([for (final r in await db.customSelect("SELECT state, lease_token, last_error_class FROM processing_jobs WHERE id='j1'").get()) r.data],
            [{'state': 'cancelled', 'lease_token': null, 'last_error_class': 'extraction_retired'}]);
        for (final table in before.keys.where((t) => t != 'processing_jobs' && !v18DroppedTables.contains(t))) {
          expect(after[table], withoutV18Columns(table, before[table]!), reason: table); // v18 删掉的表与列不比
        }
        expect(after.keys.toSet().intersection(v18DroppedTables), isEmpty);
        expect((await searchIndex(s, '小张', kinds: {'card'})).single.id, 'c1');
        expect((await searchIndex(s, '张哥', kinds: {'person'})).single.id, 'p1');
        expect(await db.customSelect("SELECT 1 FROM search_index WHERE kind='event'").get(), isEmpty, reason: 'v15 起没有事件文档');
        // 事件线已退役（v12）：索引里没有 thread；迁成的大事按名字和别名（写进说明）查到
        expect(
          await db
              .customSelect("SELECT 1 FROM search_index WHERE kind='thread' UNION ALL SELECT 1 FROM search_dirty WHERE kind='thread'")
              .get(),
          isEmpty,
        );
        for (final query in ['社区', '邻里相聚']) {
          expect(
            [for (final e in await searchBigEvents(s, query)) e.name],
            ['社区活动'],
            reason: query,
          );
        }
        expect(
          await db.customSelect('PRAGMA foreign_key_check').get(),
          isEmpty,
        );
      } finally {
        await db.close();
      }
    });
  }

  test('v4 索引版本失配的备份恢复后重建完整索引且幂等', () async {
    final path = '${temp.path}/current.db',
        backup = '${temp.path}/current.zzbak',
        restored = '${temp.path}/restored.db';
    final db = assembledDb(NativeDatabase(File(path)));
    final s = assembledStore(
      db,
      FakeClock(DateTime.utc(2026, 11, 19).millisecondsSinceEpoch),
    );
    final id = await cardCommands(s).writeCard('恢复完整索引', autoAnalyze: false);
    await db.customStatement('DELETE FROM search_index');
    await db.customStatement(
      "UPDATE settings SET value_json='\"old_index\"' WHERE name='search_index_version'",
    );
    await db.close();
    createBackup(
      dbPath: path,
      outPath: backup,
      tmpDir: temp.path,
      nowUtcMs: 100,
    );
    prepareRestore(
      backupPath: backup,
      restoreDbPath: restored,
      currentSchemaVersion: AppDb.currentSchemaVersion,
    );
    final reopened = assembledDb(NativeDatabase(File(restored)));
    try {
      final store = assembledStore(reopened, FakeClock(100));
      expect((await searchIndex(store, '完整')).single.id, id);
      final before = await store.q(
        'SELECT kind,owner_id,title,body,title_raw,body_raw FROM search_index ORDER BY kind,owner_id',
      );
      await store.tx(() => rebuildSearchIndex(reopened));
      expect(
        await store.q(
          'SELECT kind,owner_id,title,body,title_raw,body_raw FROM search_index ORDER BY kind,owner_id',
        ),
        before,
      );
    } finally {
      await reopened.close();
    }
  });
}
