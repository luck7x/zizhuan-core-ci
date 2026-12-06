import 'dart:io';

import 'package:drift/drift.dart';
import 'package:drift/native.dart';
import 'package:test/test.dart';
import 'package:timezone/data/latest.dart' as tzdata;
import 'package:zizhuan_core/people/src/commands/people.dart';
import 'package:zizhuan_core/base/src/clock.dart';
import 'package:zizhuan_core/base/src/ids.dart';
import 'package:zizhuan_core/infra/src/backup/backup.dart';
import 'package:zizhuan_core/infra/src/db/database.dart';

import '../drift/app_db/generated/schema.dart';
import '../support/v18_drop.dart';
import '../support/sample.dart';
import 'package:zizhuan_core/assembly/assembly.dart';

Future<Map<String, List<Map<String, Object?>>>> _rows(
  GeneratedDatabase db,
) async {
  final result = <String, List<Map<String, Object?>>>{};
  for (final row
      in await db
          .customSelect(
            "SELECT name FROM sqlite_master WHERE type='table' AND name NOT LIKE 'sqlite_%' AND name<>'embeddings' AND name NOT GLOB 'search_index*' AND name<>'search_dirty' "
            "AND name NOT IN ('mentions','mention_spans') AND name<>'threads' AND name NOT GLOB 'thread_*' ORDER BY name", // v9 删 mentions（v8 先原样回填）、v13 删事件线的表，见 drift 迁移测试
          )
          .get()) {
    final name = row.data['name'] as String;
    result[name] =
        (await db.customSelect(name == 'settings' ? "SELECT * FROM settings WHERE name<>'search_index_version' ORDER BY rowid" : 'SELECT * FROM "$name" ORDER BY rowid').get())
            .map((r) => r.data)
            .toList();
  }
  return result;
}

void main() {
  late Directory temp;
  setUp(() => temp = Directory.systemTemp.createTempSync('profile-backup-'));
  tearDown(() => temp.deleteSync(recursive: true));

  setUpAll(tzdata.initializeTimeZones);
  for (final version in [1, 2, 3]) {
    test('v$version备份恢复后由Drift迁到当前版本，三表和索引存在，全部旧表逐行不变', () async {
      final path = '${temp.path}/legacy.db',
          backup = '${temp.path}/old.zzbak',
          restore = '${temp.path}/restore.db';
      final previous = GeneratedHelper().databaseForVersion(
        NativeDatabase(File(path)),
        version,
      );
      for (final statement
          in legacySampleSql.split(';\n').where((s) => s.trim().isNotEmpty)) {
        await previous.customStatement(statement);
      }
      final before = await _rows(previous);
      await previous.close();
      createBackup(
        dbPath: path,
        outPath: backup,
        tmpDir: temp.path,
        nowUtcMs: 1,
      );
      prepareRestore(
        backupPath: backup,
        restoreDbPath: restore,
        currentSchemaVersion: AppDb.currentSchemaVersion,
      );
      final db = assembledDb(NativeDatabase(File(restore)));
      try {
        final after = await _rows(db);
        expect(
          (await db.customSelect('PRAGMA user_version').get())
              .single
              .data
              .values
              .single,
          AppDb.currentSchemaVersion,
        );
        // v15 取消没做完的逐卡识别任务（extraction-retire-plan §5.4），其余旧表逐行不变
        expect([for (final r in await db.customSelect("SELECT state, lease_token, last_error_class FROM processing_jobs WHERE id='j1'").get()) r.data],
            [{'state': 'cancelled', 'lease_token': null, 'last_error_class': 'extraction_retired'}]);
        for (final table in before.keys.where((t) => t != 'processing_jobs' && !v18DroppedTables.contains(t))) {
          expect(after[table], withoutV18Columns(table, before[table]!), reason: table); // v18 删掉的表与列不比
        }
        expect(after.keys.toSet().intersection(v18DroppedTables), isEmpty);
        await db.customStatement(
          "INSERT INTO processing_jobs(id,kind,subject_id,idempotency_key,state,created_utc_ms) "
          "VALUES ('info-upgrade','person_info','P','person_info:P','queued',1)",
        );
        expect(
          (await db
                  .customSelect(
                    "SELECT kind FROM processing_jobs WHERE id='info-upgrade'",
                  )
                  .get())
              .single
              .data['kind'],
          'person_info',
        );
        expect(
          (await db
                      .customSelect(
                        "SELECT sql FROM sqlite_master WHERE type='table' AND name='processing_jobs'",
                      )
                      .get())
                  .single
                  .data['sql']
              as String,
          allOf(contains("'person_info'"),contains("'resolve_people'")),
        );
        for (final table in [
          'person_fields',
          'person_groups',
          'person_group_members',
          'person_resolution_suggestions',
          'person_field_suggestions',
          'group_suggestions',
        ]) {
          expect(after[table], isEmpty);
        }
        expect(after.keys, isNot(contains('backup_meta')));
        final indexes =
            (await db
                    .customSelect(
                      "SELECT name FROM sqlite_master WHERE type='index'",
                    )
                    .get())
                .map((r) => r.data['name'])
                .toSet();
        expect(
          indexes,
          containsAll([
            'person_fields_person',
            'person_groups_name',
            'person_group_members_active',
            'person_group_members_person',
          ]),
        );
        expect(
          await db.customSelect('PRAGMA foreign_key_check').get(),
          isEmpty,
        );
      } finally {
        await db.close();
      }
    });
  }

  test('现有用户导出/备份全表快照包含三表及撤销历史，恢复后读取一致', () async {
    final path = '${temp.path}/v3.db',
        backup = '${temp.path}/v3.zzbak',
        restore = '${temp.path}/restore.db';
    final db = assembledDb(NativeDatabase(File(path))),
        s = assembledStore(db, FakeClock(100), newId: sequentialIds('profile-backup'));
    await s.x(
      "INSERT INTO people(id,display_name,palette_id,confirmed_utc_ms) VALUES ('P','乔宁',0,1)",
    );
    final commands = peopleCommands(s);
    await commands.addPersonField('P', '爱好', value: '打球');
    await commands.createGroup('朋友', personIds: ['P']);
    final fields = await readPersonFields(s, 'P'),
        groups = await readGroups(s),
        membership = await readGroupMembership(s);
    final renamed = await commands.renameGroup(groups.single.id, '球友');
    expect(renamed, isNotEmpty);
    final before = await _rows(db);
    await db.close();
    createBackup(
      dbPath: path,
      outPath: backup,
      tmpDir: temp.path,
      nowUtcMs: 100,
    );
    prepareRestore(
      backupPath: backup,
      restoreDbPath: restore,
      currentSchemaVersion: AppDb.currentSchemaVersion,
    );
    final reopened = assembledDb(NativeDatabase(File(restore))),
        store = assembledStore(reopened, FakeClock(100));
    try {
      expect(await _rows(reopened), before);
      expect(await readPersonFields(store, 'P'), fields);
      expect((await readGroups(store)).single.name, '球友');
      expect((await readGroupMembership(store))['P'], [
        (await readGroups(store)).single.id,
      ]);
      expect(membership['P'], [groups.single.id]);
      for (final table in [
        'person_fields',
        'person_groups',
        'person_group_members',
      ]) {
        expect(before[table], isNotEmpty);
      }
    } finally {
      await reopened.close();
    }
  });
}
