import 'dart:io';

import 'package:drift/drift.dart';
import 'package:drift_dev/api/migrations_native.dart';
import 'package:drift/native.dart';
import 'package:test/test.dart';
import 'package:zizhuan_core/assembly/assembly.dart';
import 'package:zizhuan_core/infra/src/db/database.dart';

import '../../support/sample.dart';
import 'generated/schema.dart';
import 'generated/schema_v1.dart' as v1;
import 'generated/schema_v4.dart' as v4;
import 'generated/schema_v5.dart' as v5;

void main() {
  setUpAll(() => driftRuntimeOptions.dontWarnAboutMultipleDatabases = true);
  tearDownAll(() => driftRuntimeOptions.dontWarnAboutMultipleDatabases = false);
  test('v1 经 v2/v3/v4 升级 v5，所有旧表逐行保留，S8 输出表两条级联外键生效', () async {
    final verifier = SchemaVerifier(GeneratedHelper()), schema = await verifier.schemaAt(1);
    final previous = v1.DatabaseAtV1(NativeDatabase.memory());
    await previous.customStatement('PRAGMA foreign_keys=ON');
    for (final statement in sampleSql.split(';\n').where((s) => s.trim().isNotEmpty)) { await previous.customStatement(statement); }
    final names = (await previous.customSelect("SELECT name FROM sqlite_master WHERE type='table' AND name NOT LIKE 'sqlite_%' AND name<>'embeddings' AND name NOT GLOB 'search_index*' AND name<>'search_dirty' ORDER BY name").get())
        .map((r) => r.data['name'] as String).toList();
    final before = <String,List<Map<String,Object?>>>{};
    for (final name in names) { before[name] = (await previous.customSelect(name == 'settings' ? "SELECT * FROM settings WHERE name<>'search_index_version' ORDER BY rowid" : 'SELECT * FROM "$name" ORDER BY rowid').get()).map((r) => r.data).toList(); }
    final db = assembledDb(schema.newConnection());
    try {
      await verifier.migrateAndValidate(db,5);
      await verifier.testWithDataIntegrity(oldVersion:1,newVersion:5,createOld:v1.DatabaseAtV1.new,createNew:v5.DatabaseAtV5.new,openTestedDatabase:assembledDb,
        createItems:(batch,_) { for (final statement in sampleSql.split(';\n').where((s)=>s.trim().isNotEmpty)) { batch.customStatement(statement); } },
        validateItems:(db) async {
      for (final name in names) { expect((await db.customSelect(name == 'settings' ? "SELECT * FROM settings WHERE name<>'search_index_version' ORDER BY rowid" : 'SELECT * FROM "$name" ORDER BY rowid').get()).map((r)=>r.data).toList(),before[name],reason:name); }
        });
      for (final statement in sampleSql.split(';\n').where((s)=>s.trim().isNotEmpty)) { await db.customStatement(statement); }
      await db.customStatement("INSERT INTO analysis_runs (id,card_id,card_revision,generation,config_hash,content_sha256,stages_json,started_utc_ms) VALUES ('r','c1',1,1,'','', '{}',1)");
      await db.customStatement("INSERT INTO thread_resolution_outputs VALUES ('a','c1','r','h','{}',1)");
      await db.customStatement("DELETE FROM analysis_runs WHERE id='r'");
      expect(await db.customSelect('SELECT * FROM thread_resolution_outputs').get(),isEmpty);
      await db.customStatement("INSERT INTO analysis_runs (id,card_id,card_revision,generation,config_hash,content_sha256,stages_json,started_utc_ms) VALUES ('s','c2',1,1,'','', '{}',1)");
      await db.customStatement("INSERT INTO thread_resolution_outputs VALUES ('b','c1','s','h','{}',1)");
      await db.customStatement("DELETE FROM cards WHERE id='c1'");
      expect(await db.customSelect('SELECT * FROM thread_resolution_outputs').get(),isEmpty);
      expect(await db.customSelect('PRAGMA foreign_key_check').get(),isEmpty);
    } finally { await db.close(); await previous.close(); }
  });

  // 时间块（docs/time-blocks-plan §2.1）：预设分类只在建库和升级到 v5 时写一次
  Future<List<String>> presets(AppDb db) async =>
      [for (final r in await db.customSelect('SELECT preset_key FROM time_categories WHERE deleted_utc_ms IS NULL ORDER BY sort_order').get()) r.data['preset_key'] as String];
  const keys = ['work', 'study', 'sport', 'rest', 'social', 'commute', 'fun', 'chores'];

  test('v4 升级 v5：建出两张表与索引，写入 8 个预设分类，旧数据不动', () async {
    final verifier = SchemaVerifier(GeneratedHelper()), schema = await verifier.schemaAt(4);
    final old = v4.DatabaseAtV4(schema.newConnection());
    await old.customStatement("INSERT INTO settings (name, value_json) VALUES ('day_boundary_min', '240')");
    await old.close();
    final db = assembledDb(schema.newConnection());
    try {
      await verifier.migrateAndValidate(db, 5);
      expect(await presets(db), keys);
      expect((await db.customSelect("SELECT value_json FROM settings WHERE name='day_boundary_min'").get()).single.data['value_json'], '240');
    } finally { await db.close(); }
  });

  test('全新安装有 8 个预设；删掉一个后重新打开不会复活', () async {
    final dir = await Directory.systemTemp.createTemp('tb_seed');
    final file = File('${dir.path}/db');
    try {
      var db = assembledDb(NativeDatabase(file));
      expect(await presets(db), keys);
      await db.customStatement("UPDATE time_categories SET deleted_utc_ms=1 WHERE preset_key='fun'");
      await db.close();
      db = assembledDb(NativeDatabase(file));
      expect(await presets(db), [for (final k in keys) if (k != 'fun') k]);
      await db.close();
    } finally { await dir.delete(recursive: true); }
  });
}
