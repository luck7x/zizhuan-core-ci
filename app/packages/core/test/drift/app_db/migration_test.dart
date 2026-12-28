
import 'package:drift/drift.dart';
import 'package:drift_dev/api/migrations_native.dart';
import 'package:drift/native.dart';
import 'package:test/test.dart';
import 'package:zizhuan_core/assembly/assembly.dart';
import 'package:zizhuan_core/base/src/clock.dart';
import 'package:zizhuan_core/base/src/tz.dart';
import 'package:zizhuan_core/infra/src/db/database.dart';
import 'package:zizhuan_core/search/src/search.dart';

import '../../support/v18_drop.dart';
import '../../support/sample.dart';
import 'generated/schema.dart';
import 'generated/schema_v1.dart' as v1;
import 'generated/schema_v4.dart' as v4;
import 'generated/schema_v5.dart' as v5;
import 'generated/schema_v6.dart' as v6;
import 'generated/schema_v7.dart' as v7;
import 'generated/schema_v8.dart' as v8;
import 'generated/schema_v9.dart' as v9;
import 'generated/schema_v10.dart' as v10;
import 'generated/schema_v11.dart' as v11;
import 'generated/schema_v12.dart' as v12;
import 'generated/schema_v13.dart' as v13;
import 'generated/schema_v14.dart' as v14;
import 'generated/schema_v20.dart' as v20;
import 'generated/schema_v21.dart' as v21;
import 'generated/schema_v22.dart' as v22;
import 'generated/schema_v23.dart' as v23;
import 'generated/schema_v24.dart' as v24;
import 'generated/schema_v25.dart' as v25;
import 'generated/schema_v26.dart' as v26;
import 'generated/schema_v27.dart' as v27;
import 'generated/schema_v28.dart' as v28;
import 'generated/schema_v29.dart' as v29;

void main() {
  setUpAll(() {
    initTimeZones(); // v11 → v12 把旧时刻换成当天日期，正式启动时先于开库初始化（main.dart）
    driftRuntimeOptions.dontWarnAboutMultipleDatabases = true;
  });
  tearDownAll(() => driftRuntimeOptions.dontWarnAboutMultipleDatabases = false);
  test('v1 经 v2…v7 升级 v8，所有旧表逐行保留，S8 输出表两条级联外键生效', () async {
    final verifier = SchemaVerifier(GeneratedHelper()), schema = await verifier.schemaAt(1);
    final previous = v1.DatabaseAtV1(NativeDatabase.memory());
    await previous.customStatement('PRAGMA foreign_keys=ON');
    for (final statement in legacySampleSql.split(';\n').where((s) => s.trim().isNotEmpty)) { await previous.customStatement(statement); }
    final names = (await previous.customSelect("SELECT name FROM sqlite_master WHERE type='table' AND name NOT LIKE 'sqlite_%' AND name<>'embeddings' AND name NOT GLOB 'search_index*' AND name<>'search_dirty' ORDER BY name").get())
        .map((r) => r.data['name'] as String).toList();
    final before = <String,List<Map<String,Object?>>>{};
    for (final name in names) { before[name] = (await previous.customSelect(name == 'settings' ? "SELECT * FROM settings WHERE name<>'search_index_version' ORDER BY rowid" : 'SELECT * FROM "$name" ORDER BY rowid').get()).map((r) => r.data).toList(); }
    final db = assembledDb(schema.newConnection());
    try {
      await verifier.migrateAndValidate(db,8);
      await verifier.testWithDataIntegrity(oldVersion:1,newVersion:8,createOld:v1.DatabaseAtV1.new,createNew:v8.DatabaseAtV8.new,openTestedDatabase:assembledDb,
        createItems:(batch,_) { for (final statement in legacySampleSql.split(';\n').where((s)=>s.trim().isNotEmpty)) { batch.customStatement(statement); } },
        validateItems:(db) async {
      for (final name in names) { expect((await db.customSelect(name == 'settings' ? "SELECT * FROM settings WHERE name<>'search_index_version' ORDER BY rowid" : 'SELECT * FROM "$name" ORDER BY rowid').get()).map((r)=>r.data).toList(),before[name],reason:name); }
        });
      for (final statement in legacySampleSql.split(';\n').where((s)=>s.trim().isNotEmpty)) { await db.customStatement(statement); }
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

  /// v15 取消没做完的逐卡识别任务（extraction-retire-plan §5.4），其它任务必须原样。
  Map<String, Object?> retired(Map<String, Object?> job, int now) =>
      job['kind'] == 'analyze_card' && !const {'done', 'dead', 'cancelled'}.contains(job['state'])
          ? {...job, 'state': 'cancelled', 'lease_token': null, 'lease_until_utc_ms': null, 'last_error_class': 'extraction_retired', 'finished_utc_ms': now}
          : job;

  test('v5 升级到 v20：想法四张表与索引建出；任务种类可用 day_thoughts；旧数据、活动任务与租约原样保留（想法在 v21 删掉）', () async {
    final verifier = SchemaVerifier(GeneratedHelper()), schema = await verifier.schemaAt(5);
    final old = v5.DatabaseAtV5(schema.newConnection());
    for (final statement in legacySampleSql.split(';\n').where((s) => s.trim().isNotEmpty)) { await old.customStatement(statement); } // 样例里有运行中、带租约的任务
    Future<List<Map<String, Object?>>> rows(GeneratedDatabase db, String table) async =>
        [for (final r in await db.customSelect('SELECT * FROM "$table" ORDER BY rowid').get()) r.data];
    await old.customStatement('INSERT INTO processing_jobs(id,kind,subject_id,idempotency_key,state,lease_token,lease_until_utc_ms,created_utc_ms) '
        "VALUES ('j9','person_info','p1','person_info:p1','running','tok9',9,3)"); // 还在用的任务：租约要原样保留
    final cards = await rows(old, 'cards'), jobs = await rows(old, 'processing_jobs');
    await old.close();
    final clock = FakeClock(DateTime.utc(2025, 11, 18, 4).millisecondsSinceEpoch);
    final db = assembledDb(schema.newConnection(), clock: clock);
    try {
      await verifier.migrateAndValidate(db, 20);
      expect(await rows(db, 'cards'), upgradedRows('cards', cards, added: false)); // v18 删掉识别列
      final now = await rows(db, 'processing_jobs');
      expect(now, [for (final j in jobs) retired(j, clock.ms)]);
      expect(now.where((j) => j['state'] == 'running' && j['lease_token'] != null).map((j) => j['id']), ['j9']);
      for (final t in ['thought_days', 'thought_candidates', 'thoughts', 'thought_rejections']) {
        expect(await rows(db, t), isEmpty);
      }
      await db.customStatement("INSERT INTO processing_jobs (id,kind,subject_id,idempotency_key,state,created_utc_ms) "
          "VALUES ('j2','day_thoughts','2026-11-28','day_thoughts:2026-11-28','queued',2)");
      await expectLater(db.customStatement("INSERT INTO processing_jobs (id,kind,subject_id,idempotency_key,state,created_utc_ms) "
          "VALUES ('j3','nope','x','nope:x','queued',2)"), throwsA(anything));
      expect(await db.customSelect('PRAGMA foreign_key_check').get(), isEmpty);
    } finally { await db.close(); }
  });

  test('v6 升级到当前版本：三种人物覆盖全部行原样搬到 card_person_overrides（id、签名、值、作废链、命令两列）；锚点补全、needs_review、orphaned；事件级覆盖留在原表', () async {
    final verifier = SchemaVerifier(GeneratedHelper()), schema = await verifier.schemaAt(6);
    final old = v6.DatabaseAtV6(schema.newConnection());
    for (final statement in legacySampleSql.split(';\n').where((s) => s.trim().isNotEmpty)) { await old.customStatement(statement); }
    await old.customStatement("INSERT INTO command_log(id,kind,card_id,args_json,created_utc_ms) VALUES ('cmd2','overrideMention','c1','{}',2)");
    await old.customStatement('INSERT INTO event_identities (event_key,card_id,anchor_revision,anchor_start,anchor_end,anchor_text,anchor_before,anchor_after,state,created_utc_ms) '
        "VALUES ('e1','c1',1,0,7,'晚上跟小张吃饭','','','active',1), ('e2','c1',1,0,7,'晚上跟小张吃饭','','','retired',1)");
    const cols = 'id,card_id,base_revision,target_kind,event_key,anchor_start,anchor_end,anchor_text,anchor_before,anchor_after,target_signature,operation,value_json,remap_state,created_utc_ms,revoked_utc_ms,origin_command_id,revoked_by_command_id';
    await old.customStatement('INSERT INTO user_overrides ($cols) VALUES '
        "('o1','c1',1,'person_binding',NULL,3,5,'小张','晚上跟','吃饭','pending:k1','set','{\"person_id\":\"p1\"}','ok',1,NULL,'cmd1',NULL),"
        "('o2','c1',1,'mention','e1',3,5,'小张','晚上跟','吃饭','alias:小张','set','{\"person_id\":\"p1\",\"role\":\"participant\"}','remapped',2,5,'cmd1','cmd2'),"
        "('o3','c1',1,'mention_add','e1',0,7,'晚上跟小张吃饭','','','person:p1','add','{\"person_id\":\"p1\",\"role\":\"mentioned\"}','ok',3,NULL,'cmd2',NULL),"
        "('o4','c1',1,'mention','e1',NULL,NULL,NULL,NULL,NULL,'add:o3','delete',NULL,'ok',4,NULL,'cmd2',NULL),"
        "('o5','c1',2,'mention','e1',NULL,NULL,NULL,NULL,NULL,'person:p1','reset',NULL,'ok',5,NULL,'cmd2',NULL),"
        "('o6','c1',1,'mention','e2',NULL,NULL,NULL,NULL,NULL,'alias:小张','delete',NULL,'ok',6,NULL,'cmd2',NULL),"
        "('o7','c1',1,'mention','gone',NULL,NULL,NULL,NULL,NULL,'alias:小张','delete',NULL,'ok',7,NULL,'cmd2',NULL),"
        "('o8','c1',1,'event_summary','e1',0,7,'晚上跟小张吃饭','','',NULL,'set','{\"summary\":\"吃饭\"}','ok',8,NULL,'cmd2',NULL)");
    Future<List<Map<String, Object?>>> rows(GeneratedDatabase db, String sql) async => [for (final r in await db.customSelect(sql).get()) r.data];
    final before = {for (final r in await rows(old, 'SELECT * FROM user_overrides ORDER BY rowid')) r['id']: r};
    await old.close();
    final db = assembledDb(schema.newConnection());
    try {
      await verifier.migrateAndValidate(db, 17); // v18 删掉 user_overrides、event_identities：搬迁与撤销在它们还在的最后一版上核对
      expect([for (final r in await rows(db, 'SELECT id FROM user_overrides')) r['id']], ['o8'], reason: '事件级覆盖留在原表');
      final moved = {for (final r in await rows(db, 'SELECT * FROM card_person_overrides ORDER BY rowid')) r['id']: r};
      expect(moved.keys, ['o1', 'o2', 'o3', 'o4', 'o5', 'o6', 'o7'], reason: '有效与已作废的都搬，id 不变');
      const same = ['card_id', 'base_revision', 'target_kind', 'event_key', 'target_signature', 'operation', 'value_json', 'created_utc_ms',
        'revoked_utc_ms', 'origin_command_id', 'revoked_by_command_id'];
      for (final id in moved.keys) {
        for (final c in same) { expect(moved[id]![c], before[id]![c], reason: '$id.$c'); }
      }
      for (final id in ['o1', 'o2', 'o3']) {
        for (final c in ['anchor_start', 'anchor_end', 'anchor_text', 'anchor_before', 'anchor_after', 'remap_state']) {
          expect(moved[id]![c], before[id]![c], reason: '$id.$c：自己有锚点的照搬');
        }
      }
      expect(moved['o4'], allOf(containsPair('anchor_start', 0), containsPair('anchor_end', 7), containsPair('anchor_text', '晚上跟小张吃饭'),
          containsPair('remap_state', 'ok')), reason: '只有事件键：用 active 且同版本的事件身份锚点补，状态照原样');
      expect(moved['o5']!['remap_state'], 'needs_review', reason: '身份锚点版本与覆盖的 base_revision 不同');
      expect(moved['o6']!['remap_state'], 'needs_review', reason: '身份已退役');
      expect(moved['o7'], allOf(containsPair('remap_state', 'orphaned'), containsPair('anchor_start', null), containsPair('anchor_text', null)),
          reason: '找不到身份：orphaned，锚点留空');
      // 撤销按 origin / revoked_by 两列找行：新表在 commandOwnedTables 里，旧命令的行照样找得到
      expect([for (final r in await rows(db, "SELECT id FROM card_person_overrides WHERE origin_command_id='cmd1' OR revoked_by_command_id='cmd1' ORDER BY id")) r['id']],
          ['o1', 'o2']);
      // 事件身份删除不再连带删掉人物纠正（没有外键）
      await db.customStatement("DELETE FROM event_identities WHERE event_key='e2'");
      expect(await rows(db, "SELECT id FROM card_person_overrides WHERE id='o6'"), hasLength(1));
      await expectLater(db.customStatement('INSERT INTO card_person_overrides (id,card_id,base_revision,target_kind,target_signature,operation,remap_state,created_utc_ms) '
          "VALUES ('x','c1',1,'mention','alias:小张','delete','ok',9)"), throwsA(anything), reason: '不是 orphaned 就必须有锚点');
      expect(await db.customSelect('PRAGMA foreign_key_check').get(), isEmpty);
      // 升级前的命令照常可撤销：cmd2 新建的人物行作废，它作废过的 o2 还原；事件的那一行已退役，不作废也不还原
      final event = (await rows(db, "SELECT * FROM user_overrides WHERE id='o8'")).single;
      final undoId = await undoCommands(assembledStore(db, FakeClock(100))).undo('cmd2');
      expect([for (final r in await rows(db, "SELECT id FROM card_person_overrides WHERE revoked_by_command_id='$undoId' ORDER BY id")) r['id']],
          ['o3', 'o4', 'o5', 'o6', 'o7']);
      expect((await rows(db, "SELECT * FROM user_overrides WHERE id='o8'")).single, event);
      expect((await rows(db, "SELECT revoked_utc_ms, revoked_by_command_id FROM card_person_overrides WHERE id='o2'")).single,
          {'revoked_utc_ms': null, 'revoked_by_command_id': null});
    } finally { await db.close(); }
  });

  test('v7 升级 v8：卡级人物结果按现有 mentions 原样回填（id、段序与范围、证据标识、来源版本与轮次、按起点排的位置）', () async {
    final verifier = SchemaVerifier(GeneratedHelper()), schema = await verifier.schemaAt(7);
    final old = v7.DatabaseAtV7(schema.newConnection());
    for (final statement in legacySampleSql.split(';\n').where((s) => s.trim().isNotEmpty)) { await old.customStatement(statement); }
    await old.customStatement("INSERT INTO analysis_runs (id,card_id,card_revision,generation,config_hash,content_sha256,stages_json,started_utc_ms) VALUES ('r1','c1',1,1,'','','{}',1)");
    await old.customStatement('INSERT INTO event_identities (event_key,card_id,anchor_revision,anchor_start,anchor_end,anchor_text,anchor_before,anchor_after,state,created_utc_ms) '
        "VALUES ('e1','c1',1,0,7,'晚上跟小张吃饭','','','active',1)");
    await old.customStatement('INSERT INTO events (event_key,card_id,source_revision,source_run_id,ordinal,span_start,span_end,summary,tense,occurs_precision,occurs_status,occurs_source,sort_utc_ms) '
        "VALUES ('e1','c1',1,'r1',0,0,7,'吃饭','past','unknown','none','default_input',1)");
    await old.customStatement('INSERT INTO mentions (id,event_key,person_id,pending_person_key,role,surface,descriptor,source,selectors) VALUES '
        "('m1','e1','p1',NULL,'participant','小张','','user','[\"alias:小张\"]'), ('m2','e1',NULL,'k-wang','mentioned','小王','同事','ai','[\"alias:小王\"]')");
    await old.customStatement("INSERT INTO mention_spans (mention_id,span_start,span_end) VALUES ('m1',5,7), ('m1',3,5)");
    await old.close();
    final db = assembledDb(schema.newConnection());
    try {
      await verifier.migrateAndValidate(db, 8);
      final rows = [for (final r in await db.customSelect('SELECT * FROM card_people ORDER BY rowid').get()) r.data];
      expect(rows, [
        {'id': 'm1', 'card_id': 'c1', 'card_revision': 1, 'run_id': 'r1', 'segment': 0, 'segment_start': 0, 'segment_end': 7, 'evidence_key': 'e1',
          'person_id': 'p1', 'pending_key': null, 'role': 'participant', 'surface': '小张', 'descriptor': '', 'source': 'user',
          'selectors': '["alias:小张"]', 'spans_json': '[[3,5],[5,7]]'},
        {'id': 'm2', 'card_id': 'c1', 'card_revision': 1, 'run_id': 'r1', 'segment': 0, 'segment_start': 0, 'segment_end': 7, 'evidence_key': 'e1',
          'person_id': null, 'pending_key': 'k-wang', 'role': 'mentioned', 'surface': '小王', 'descriptor': '同事', 'source': 'ai',
          'selectors': '["alias:小王"]', 'spans_json': '[]'},
      ]);
      expect(await db.customSelect('PRAGMA foreign_key_check').get(), isEmpty);
    } finally { await db.close(); }
  });

  // 人物出现改读 card_people（docs/day-layer-plan.md D1）：v9 删 mentions / mention_spans
  const mentionRows = [
    "INSERT INTO analysis_runs (id,card_id,card_revision,generation,config_hash,content_sha256,stages_json,started_utc_ms) VALUES ('r1','c1',1,1,'','','{}',1)",
    'INSERT INTO event_identities (event_key,card_id,anchor_revision,anchor_start,anchor_end,anchor_text,anchor_before,anchor_after,state,created_utc_ms) '
        "VALUES ('e1','c1',1,0,7,'晚上跟小张吃饭','','','active',1)",
    'INSERT INTO events (event_key,card_id,source_revision,source_run_id,ordinal,span_start,span_end,summary,tense,occurs_precision,occurs_status,occurs_source,sort_utc_ms) '
        "VALUES ('e1','c1',1,'r1',0,0,7,'吃饭','past','unknown','none','default_input',1)",
    'INSERT INTO mentions (id,event_key,person_id,pending_person_key,role,surface,descriptor,source,selectors) VALUES '
        "('m1','e1','p1',NULL,'participant','小张','','user','[\"alias:小张\"]'), ('m2','e1',NULL,'k-wang','mentioned','小王','同事','ai','[\"alias:小王\"]')",
    "INSERT INTO mention_spans (mention_id,span_start,span_end) VALUES ('m1',5,7), ('m1',3,5)",
  ];
  Future<List<Map<String, Object?>>> tableRows(GeneratedDatabase db, String table) async => [
        for (final r in await db.customSelect(table == 'settings' ? "SELECT * FROM settings WHERE name<>'search_index_version' ORDER BY rowid" : 'SELECT * FROM "$table" ORDER BY rowid').get()) r.data,
      ];
  Future<List<String>> keptTables(GeneratedDatabase db) async => [
        for (final r in await db.customSelect("SELECT name FROM sqlite_master WHERE type='table' AND name NOT LIKE 'sqlite_%' AND name NOT GLOB 'search_index*' "
            "AND name<>'search_dirty' AND name NOT IN ('mentions','mention_spans') ORDER BY name").get())
          r.data['name'] as String,
      ];
  Future<List<Object?>> droppedObjects(GeneratedDatabase db) async =>
      [for (final r in await db.customSelect("SELECT name FROM sqlite_master WHERE name IN ('mentions','mention_spans') OR name GLOB 'mentions_*'").get()) r.data['name']];
  const threadTableNames = {'threads', 'thread_aliases', 'thread_status_history', 'thread_event_links', 'thread_suggestions', 'thread_resolution_outputs'};
  // v13 起：表、索引、触发器里都不再有事件线（列名 thread_id 除外）
  Future<List<Object?>> threadObjects(GeneratedDatabase db) async => [
        for (final r in await db.customSelect("SELECT name FROM sqlite_master WHERE tbl_name IN ('${threadTableNames.join("','")}') "
            "OR (type='trigger' AND (sql LIKE '%thread%' OR name LIKE '%thread%')) OR sql LIKE '%REFERENCES threads%' OR sql LIKE '%REFERENCES \"threads\"%'").get())
          r.data['name'],
      ];

  test('v8 升级 v9：删 mentions / mention_spans（含已有行与索引），card_people 与其余表逐行保留', () async {
    final verifier = SchemaVerifier(GeneratedHelper()), schema = await verifier.schemaAt(8);
    final old = v8.DatabaseAtV8(schema.newConnection());
    for (final statement in legacySampleSql.split(';\n').where((s) => s.trim().isNotEmpty)) { await old.customStatement(statement); }
    for (final statement in mentionRows) { await old.customStatement(statement); }
    await old.customStatement('INSERT INTO card_people (id,card_id,card_revision,run_id,segment,segment_start,segment_end,evidence_key,person_id,pending_key,role,surface,descriptor,source,selectors,spans_json) '
        "VALUES ('m1','c1',1,'r1',0,0,7,'e1','p1',NULL,'participant','小张','','user','[\"alias:小张\"]','[[3,5],[5,7]]')");
    final tables = await keptTables(old), before = {for (final t in tables) t: await tableRows(old, t)};
    expect(before['card_people'], hasLength(1));
    await old.close();
    final db = assembledDb(schema.newConnection());
    try {
      await verifier.migrateAndValidate(db, 9);
      expect(await droppedObjects(db), isEmpty);
      expect(await keptTables(db), tables);
      for (final t in tables) { expect(await tableRows(db, t), before[t], reason: t); }
      expect(await db.customSelect('PRAGMA foreign_key_check').get(), isEmpty);
    } finally { await db.close(); }
  });

  test('v7 升级到当前版本：mentions 先经 v8 原样回填进 card_people，再在 v9 删除', () async {
    final verifier = SchemaVerifier(GeneratedHelper()), schema = await verifier.schemaAt(7);
    final old = v7.DatabaseAtV7(schema.newConnection());
    for (final statement in legacySampleSql.split(';\n').where((s) => s.trim().isNotEmpty)) { await old.customStatement(statement); }
    for (final statement in mentionRows) { await old.customStatement(statement); }
    await old.close();
    final db = assembledDb(schema.newConnection());
    try {
      await verifier.migrateAndValidate(db, AppDb.currentSchemaVersion);
      expect(await droppedObjects(db), isEmpty);
      expect([for (final r in await db.customSelect('SELECT id, evidence_key, person_id, pending_key, role, surface, spans_json FROM card_people ORDER BY rowid').get()) r.data], [
        {'id': 'm1', 'evidence_key': 'e1', 'person_id': 'p1', 'pending_key': null, 'role': 'participant', 'surface': '小张', 'spans_json': '[[3,5],[5,7]]'},
        {'id': 'm2', 'evidence_key': 'e1', 'person_id': null, 'pending_key': 'k-wang', 'role': 'mentioned', 'surface': '小王', 'spans_json': '[]'},
      ]);
      expect(await db.customSelect('PRAGMA foreign_key_check').get(), isEmpty);
    } finally { await db.close(); }
  });

  test('v1 升级到当前版本：整条升级链通过校验，样例数据逐行保留，旧表不复活', () async {
    final verifier = SchemaVerifier(GeneratedHelper()), schema = await verifier.schemaAt(1);
    final old = v1.DatabaseAtV1(schema.newConnection());
    for (final statement in legacySampleSql.split(';\n').where((s) => s.trim().isNotEmpty)) { await old.customStatement(statement); }
    final tables = [for (final t in await keptTables(old)) if (t != 'embeddings' && !threadTableNames.contains(t) && !v18DroppedTables.contains(t)) t],
        before = {for (final t in tables) t: upgradedRows(t, await tableRows(old, t))};
    await old.close();
    final clock = FakeClock(DateTime.utc(2025, 11, 18, 4).millisecondsSinceEpoch);
    final db = assembledDb(schema.newConnection(), clock: clock);
    try {
      await verifier.migrateAndValidate(db, AppDb.currentSchemaVersion);
      expect(await droppedObjects(db), isEmpty);
      expect([for (final r in await db.customSelect("SELECT name FROM sqlite_master WHERE type='table'").get()) r.data['name']].where(v18DroppedTables.contains), isEmpty);
      for (final t in tables) {
        expect(await tableRows(db, t), t == 'processing_jobs' ? [for (final j in before[t]!) retired(j, clock.ms)] : before[t], reason: t);
      }
      expect(await db.customSelect('PRAGMA foreign_key_check').get(), isEmpty);
    } finally { await db.close(); }
  });

  test('v9 升级 v10：建出全天整理 v2 的五张表（空）、索引与触发器；旧数据逐行保留', () async {
    final verifier = SchemaVerifier(GeneratedHelper()), schema = await verifier.schemaAt(9);
    final old = v9.DatabaseAtV9(schema.newConnection());
    for (final statement in legacySampleSql.split(';\n').where((s) => s.trim().isNotEmpty)) { await old.customStatement(statement); }
    final tables = await keptTables(old), before = {for (final t in tables) t: await tableRows(old, t)};
    await old.close();
    final db = assembledDb(schema.newConnection());
    try {
      await verifier.migrateAndValidate(db, 10);
      for (final t in tables) { expect(await tableRows(db, t), before[t], reason: t); }
      for (final t in ['day_publishes', 'day_scenes', 'day_scene_sources', 'day_scene_people', 'day_scene_overrides']) { expect(await tableRows(db, t), isEmpty, reason: t); }
      expect([for (final r in await db.customSelect("SELECT name FROM sqlite_master WHERE type='trigger' AND name GLOB 'day_scene*' ORDER BY name").get()) r.data['name']], [
        'day_scene_overrides_same_day_insert', 'day_scene_overrides_same_day_update', 'day_scenes_date_fixed',
        'day_scenes_publish_same_day_insert', 'day_scenes_publish_same_day_update',
      ]);
      expect(await db.customSelect('PRAGMA foreign_key_check').get(), isEmpty);
    } finally { await db.close(); }
  });

  test('v10 升级 v11：建出大事两张表（空）与索引，时间块加 big_event_id 列（旧块为空）；旧数据逐行保留', () async {
    final verifier = SchemaVerifier(GeneratedHelper()), schema = await verifier.schemaAt(10);
    final old = v10.DatabaseAtV10(schema.newConnection());
    for (final statement in legacySampleSql.split(';\n').where((s) => s.trim().isNotEmpty)) { await old.customStatement(statement); }
    await old.customStatement("INSERT INTO time_blocks (id, title, start_utc_ms, end_utc_ms, tz, created_utc_ms, updated_utc_ms) "
        "VALUES ('b1', '写论文', 1800000000000, 1800003600000, 'Asia/Shanghai', 1, 1)");
    final tables = await keptTables(old), before = {for (final t in tables) t: await tableRows(old, t)};
    await old.close();
    final db = assembledDb(schema.newConnection());
    try {
      await verifier.migrateAndValidate(db, 11);
      for (final t in tables) {
        final rows = await tableRows(db, t);
        expect(t == 'time_blocks' ? [for (final r in rows) {...r}..remove('big_event_id')] : rows, before[t], reason: t);
      }
      expect([for (final r in await tableRows(db, 'time_blocks')) r['big_event_id']], [null]);
      for (final t in ['big_events', 'card_event_links']) { expect(await tableRows(db, t), isEmpty, reason: t); }
      expect([for (final r in await db.customSelect("SELECT name FROM sqlite_master WHERE type='index' AND name IN "
          "('big_events_name','card_event_links_event','time_blocks_big_event') ORDER BY name").get()) r.data['name']],
          ['big_events_name', 'card_event_links_event', 'time_blocks_big_event']);
      expect(await db.customSelect('PRAGMA foreign_key_check').get(), isEmpty);
    } finally { await db.close(); }
  });

  test('v11 升级 v12：事件线迁成大事与卡片关联；三种事件线任务取消（运行中的清租约）、五种待确认过期、设置键与搜索项删除；其余逐行保留', () async {
    final verifier = SchemaVerifier(GeneratedHelper()), schema = await verifier.schemaAt(11);
    final old = v11.DatabaseAtV11(schema.newConnection());
    for (final statement in legacySampleSql.split(';\n').where((s) => s.trim().isNotEmpty)) { await old.customStatement(statement); }
    for (final sql in [
      "INSERT INTO analysis_runs(id,card_id,card_revision,generation,config_hash,content_sha256,outcome,stages_json,started_utc_ms) VALUES ('r','c1',1,1,'h','h','done','{}',1)",
      "UPDATE cards SET current_run_id='r' WHERE id='c1'",
      "INSERT INTO event_identities VALUES ('e','c1',1,0,7,'晚上跟小张吃饭','','','active',1)",
      "INSERT INTO events(event_key,card_id,source_revision,source_run_id,ordinal,span_start,span_end,summary,tense,occurs_precision,occurs_status,occurs_source,sort_utc_ms) "
          "VALUES ('e','c1',1,'r',0,0,7,'朋友聚餐','past','unknown','none','default_input',1)",
      "INSERT INTO threads(id,title,status,started_utc_ms,created_utc_ms) VALUES ('t','朋友聚餐','ended',1763150000000,1),('u','旧事','active',NULL,2)",
      "UPDATE threads SET archived_utc_ms=5 WHERE id='u'",
      "INSERT INTO thread_status_history(id,thread_id,status,effective_utc_ms,recorded_utc_ms,source) VALUES ('h','t','ended',1763200000000,1763200000000,'user')",
      "INSERT INTO thread_event_links(id,thread_id,event_key,state,via) VALUES ('l','t','e','linked','manual')",
      "INSERT INTO processing_jobs(id,kind,subject_id,idempotency_key,state,lease_token,lease_until_utc_ms,created_utc_ms) VALUES ('jt','resolve_threads','c1','threads:c1','running','tok',9,3)",
      "INSERT INTO processing_jobs(id,kind,subject_id,idempotency_key,state,created_utc_ms) VALUES ('js','suggest_threads','day','suggest:day','queued',3),('jd','evaluate_status','t','eval:t','done',3)",
      "INSERT INTO pending_confirmations(id,kind,dedupe_key,card_id,thread_id,payload_json,state,created_utc_ms) VALUES ('p1','checkin','checkin:t',NULL,'t','{}','open',4)",
      "INSERT INTO settings VALUES ('threads_evaluated_day','\"2026-11-14\"'),('thread_cooldown_matches:x','{}'),('suggestion_keywords:y','[]'),('day_boundary_min','240')",
    ]) {
      await old.customStatement(sql);
    }
    // 写旧事件线时触发器已登记 thread 脏项
    expect(await old.customSelect("SELECT 1 FROM search_dirty WHERE kind='thread' AND owner_id='t'").get(), hasLength(1));
    final tables = await keptTables(old), before = {for (final t in tables) t: await tableRows(old, t)};
    await old.close();
    final db = assembledDb(schema.newConnection());
    try {
      await verifier.migrateAndValidate(db, 12);
      const changed = {'processing_jobs', 'pending_confirmations', 'settings', 'big_events', 'card_event_links'};
      for (final t in tables.where((t) => !changed.contains(t))) { expect(await tableRows(db, t), before[t], reason: t); }
      final events = await db.customSelect('SELECT legacy_thread_id,name,status,started_date,ended_date,deleted_utc_ms FROM big_events ORDER BY sort_order').get();
      expect([for (final r in events) '${r.data['legacy_thread_id']}|${r.data['name']}|${r.data['status']}|${r.data['started_date']}|${r.data['ended_date']}|${r.data['deleted_utc_ms']}'],
          ['t|朋友聚餐|ended|2025-11-14|2025-11-15|null', 'u|旧事|active|1970-01-01|null|5']);
      expect([for (final r in await db.customSelect('SELECT card_id,source,state,basis_card_revision FROM card_event_links').get()) r.data],
          [{'card_id': 'c1', 'source': 'migrated', 'state': 'linked', 'basis_card_revision': 1}]);
      expect([for (final r in await db.customSelect("SELECT id,state,lease_token,lease_until_utc_ms,last_error_class FROM processing_jobs WHERE id IN ('jt','js','jd','j1') ORDER BY id").get()) r.data], [
        {'id': 'j1', 'state': 'running', 'lease_token': 'tok', 'lease_until_utc_ms': 9, 'last_error_class': null},
        {'id': 'jd', 'state': 'done', 'lease_token': null, 'lease_until_utc_ms': null, 'last_error_class': null},
        {'id': 'js', 'state': 'cancelled', 'lease_token': null, 'lease_until_utc_ms': null, 'last_error_class': 'threads_retired'},
        {'id': 'jt', 'state': 'cancelled', 'lease_token': null, 'lease_until_utc_ms': null, 'last_error_class': 'threads_retired'},
      ]);
      expect((await db.customSelect("SELECT state FROM pending_confirmations WHERE id='p1'").getSingle()).data['state'], 'expired');
      expect([for (final r in await db.customSelect('SELECT name FROM settings ORDER BY name').get()) r.data['name']], contains('day_boundary_min'));
      expect(await db.customSelect("SELECT 1 FROM settings WHERE name IN ('threads_evaluated_day') OR name GLOB 'thread_cooldown_matches:*' OR name GLOB 'suggestion_keywords:*'").get(), isEmpty);
      expect(await db.customSelect("SELECT 1 FROM search_dirty WHERE kind='thread'").get(), isEmpty);
      expect(await db.customSelect('PRAGMA foreign_key_check').get(), isEmpty);
    } finally { await db.close(); }
  });

  test('v12 升级 v13：删事件线六张表与会读它们的触发器；两张引用表只去掉外键，历史行保留、归属覆盖作废；删表后写卡、改卡、删卡、搜索照常', () async {
    final verifier = SchemaVerifier(GeneratedHelper()), schema = await verifier.schemaAt(12);
    final old = v12.DatabaseAtV12(schema.newConnection());
    for (final statement in legacySampleSql.split(';\n').where((s) => s.trim().isNotEmpty)) { await old.customStatement(statement); }
    for (final sql in [
      "INSERT INTO analysis_runs(id,card_id,card_revision,generation,config_hash,content_sha256,outcome,stages_json,started_utc_ms) VALUES ('r','c1',1,1,'h','h','done','{}',1)",
      "UPDATE cards SET current_run_id='r' WHERE id='c1'",
      "INSERT INTO event_identities VALUES ('e','c1',1,0,7,'晚上跟小张吃饭','','','active',1)",
      "INSERT INTO events(event_key,card_id,source_revision,source_run_id,ordinal,span_start,span_end,summary,tense,occurs_precision,occurs_status,occurs_source,sort_utc_ms) "
          "VALUES ('e','c1',1,'r',0,0,7,'朋友聚餐','past','unknown','none','default_input',1)",
      "INSERT INTO threads(id,title,status,created_utc_ms) VALUES ('t','朋友聚餐','active',1)",
      "INSERT INTO thread_aliases VALUES ('a','t','饭局','饭局',1)",
      "INSERT INTO thread_status_history(id,thread_id,status,effective_utc_ms,recorded_utc_ms,source) VALUES ('h','t','active',1,1,'user')",
      "INSERT INTO thread_event_links(id,thread_id,event_key,state,via) VALUES ('l','t','e','linked','manual')",
      "INSERT INTO thread_suggestions(id,signature,member_event_keys_json,member_card_ids_json,state,created_utc_ms) VALUES ('s','sig','[]','[]','rejected',1)",
      "INSERT INTO thread_resolution_outputs VALUES ('x','c1','r','h','{}',1)",
      "INSERT INTO command_log(id,kind,card_id,args_json,created_utc_ms) VALUES ('cmd2','linkThread','c1','{}',2)",
      "INSERT INTO user_overrides(id,card_id,base_revision,target_kind,event_key,thread_id,operation,value_json,created_utc_ms,revoked_utc_ms,origin_command_id,revoked_by_command_id) VALUES "
          "('o1','c1',1,'thread_link','e','t','set','{\"state\":\"linked\"}',1,NULL,'cmd2',NULL),('o2','c1',1,'thread_link','e','t','delete',NULL,2,3,'cmd1','cmd2')",
      "INSERT INTO big_events(id,name,note,status,started_date,color_argb,sort_order,legacy_thread_id,created_utc_ms,updated_utc_ms) "
          "VALUES ('b1','朋友聚餐','','active','2025-11-14',4279206878,0,'t',1,1),('b2','搬家','','active','2025-11-14',4279206878,1,NULL,1,1)",
      "INSERT INTO card_event_links(card_id,big_event_id,source,state,basis_card_revision,created_utc_ms,updated_utc_ms) "
          "VALUES ('c1','b1','migrated','linked',1,1,1),('c1','b2','user','removed',1,1,1)",
      "INSERT INTO time_blocks(id,title,start_utc_ms,end_utc_ms,tz,big_event_id,created_utc_ms,updated_utc_ms) "
          "VALUES ('tb1','聚餐',1800000000000,1800003600000,'Asia/Shanghai','b1',1,1)",
      "INSERT INTO user_overrides(id,card_id,base_revision,target_kind,event_key,operation,value_json,created_utc_ms) VALUES "
          "('o3','c1',1,'event_summary','e','set','{\"summary\":\"吃饭\"}',4)",
      "INSERT INTO pending_confirmations(id,kind,dedupe_key,thread_id,payload_json,state,created_utc_ms,resolved_utc_ms) VALUES ('p1','checkin','checkin:t','t','{}','expired',4,5)",
      "INSERT INTO pending_confirmations(id,kind,dedupe_key,card_id,payload_json,state,created_utc_ms) VALUES ('p2','new_person','person:c1','c1','{}','open',4)",
      "INSERT INTO search_index(kind,owner_id,title,body,title_raw,body_raw,doc_key) VALUES ('thread','t','x','x','x','x','doct')",
    ]) {
      await old.customStatement(sql);
    }
    expect(await old.customSelect("SELECT 1 FROM search_dirty WHERE kind='thread'").get(), isNotEmpty, reason: 'v12 的触发器还会登记 thread 脏项');
    final tables = [for (final t in await keptTables(old)) if (!threadTableNames.contains(t)) t], before = {for (final t in tables) t: await tableRows(old, t)};
    await old.close();
    final db = assembledDb(schema.newConnection());
    try {
      await verifier.migrateAndValidate(db, 13); // 表、索引、触发器与新装一致
      expect(await threadObjects(db), isEmpty);
      expect(await keptTables(db), tables);
      for (final t in tables.where((t) => t != 'user_overrides')) { expect(await tableRows(db, t), before[t], reason: t); }
      final overrides = await tableRows(db, 'user_overrides');
      expect([for (final r in overrides) {...r}..remove('revoked_utc_ms')], [for (final r in before['user_overrides']!) {...r}..remove('revoked_utc_ms')]);
      final revoked = {for (final r in overrides) r['id']: r['revoked_utc_ms']};
      expect([revoked['o1'] != null, revoked['o2'], revoked['o3']], [true, 3, null], reason: '生效中的归属作废，已作废的不动，别的覆盖不动');
      expect(await db.customSelect("SELECT 1 FROM search_index WHERE kind='thread' UNION ALL SELECT 1 FROM search_dirty WHERE kind='thread'").get(), isEmpty);
      expect(await db.customSelect('PRAGMA foreign_key_check').get(), isEmpty);
    } finally { await db.close(); }

    // 接着升级到当前版本再真实写入（用户的库会一路升上来）：卡片、人物的触发器都不再读事件线的表；外键已打开
    final current = assembledDb(schema.newConnection());
    try {
      final db = current;
      final s = assembledStore(db, FakeClock(DateTime.utc(2026, 11, 30, 4).millisecondsSinceEpoch)), cards = cardCommands(s);
      Future<List<String>> found(String q) async => [for (final hit in await searchIndex(s, q, kinds: {'card'})) hit.id];
      final id = await cards.writeCard('周末去爬山', autoAnalyze: false);
      expect(await found('爬山'), [id]);
      await cards.editCard(id, '周末去游泳', expectedRevision: 1);
      expect([await found('爬山'), await found('游泳')], [isEmpty, [id]]);
      await db.customStatement("DELETE FROM card_revisions WHERE card_id='c1'"); // 样例给还在第 1 版的 c1 造了第 1 版归档，真实数据不会有
      await cards.editCard('c1', '晚上跟小张吃饭，聊了很久', expectedRevision: 1); // 事件的覆盖（user_overrides）与 events 在 v18 已删
      expect([for (final r in await tableRows(db, 'card_event_links')) '${r['big_event_id']}|${r['state']}'], ['b1|linked', 'b2|removed']);
      await db.customStatement("UPDATE people SET display_name='张三' WHERE id='p1'");
      await cards.deleteCard(id);
      expect(await found('游泳'), isEmpty);
      await db.customStatement("DELETE FROM cards WHERE id='c1'");
      expect(await tableRows(db, 'card_event_links'), isEmpty, reason: '删卡照样级联删掉它的大事关联');
      expect(await db.customSelect('PRAGMA foreign_key_check').get(), isEmpty);
    } finally { await db.close(); }
  });

  test('v13 升级 v14：任务种类可用 day_people，运行中的任务与租约原样；认人来源、批次、整理等待六张空表；人物纠正加 segment_local（旧行为 0）；其余逐行保留', () async {
    final verifier = SchemaVerifier(GeneratedHelper()), schema = await verifier.schemaAt(13);
    final old = v13.DatabaseAtV13(schema.newConnection());
    for (final statement in legacySampleSql.split(';\n').where((s) => s.trim().isNotEmpty)) { await old.customStatement(statement); }
    await old.customStatement('INSERT INTO card_person_overrides (id,card_id,base_revision,target_kind,anchor_start,anchor_end,anchor_text,anchor_before,anchor_after,'
        "target_signature,operation,value_json,created_utc_ms,origin_command_id) VALUES ('o1','c1',1,'mention',3,5,'小张','晚上跟','吃饭','alias:小张','delete',NULL,1,'cmd1')");
    final tables = await keptTables(old), before = {for (final t in tables) t: await tableRows(old, t)};
    await old.close();
    final db = assembledDb(schema.newConnection());
    try {
      await verifier.migrateAndValidate(db, 14);
      for (final t in tables) {
        final rows = await tableRows(db, t);
        expect(t == 'card_person_overrides' ? [for (final r in rows) {...r}..remove('segment_local')] : rows, before[t], reason: t);
      }
      expect([for (final r in await tableRows(db, 'card_person_overrides')) r['segment_local']], [0]);
      for (final t in ['card_people_state', 'card_person_refs', 'card_person_occurrences', 'card_person_segments', 'day_people_batch', 'day_summary_waits']) {
        expect(await tableRows(db, t), isEmpty, reason: t);
      }
      await db.customStatement("INSERT INTO processing_jobs (id,kind,subject_id,idempotency_key,state,created_utc_ms) "
          "VALUES ('jp','day_people','2025-11-14','day_people:2025-11-14','queued',4)");
      // 批次跟着任务和卡片删除；代际、观察要成套
      await db.customStatement("INSERT INTO day_people_batch VALUES ('jp',1,'c2',1,1)");
      await db.customStatement("DELETE FROM processing_jobs WHERE id='jp'");
      expect(await tableRows(db, 'day_people_batch'), isEmpty);
      await db.customStatement("INSERT INTO card_people_state (card_id) VALUES ('c2')");
      for (final bad in [
        "UPDATE card_people_state SET observation_id='x' WHERE card_id='c2'",
        "UPDATE card_people_state SET observation_id='x',card_revision=1,source='day_people',observed_generation=2 WHERE card_id='c2'", // 代际不能超前
        "INSERT INTO card_person_overrides (id,card_id,base_revision,target_kind,target_signature,operation,remap_state,created_utc_ms,segment_local) VALUES ('o2','c1',1,'mention','alias:x','delete','orphaned',1,2)",
      ]) {
        await expectLater(db.customStatement(bad), throwsA(anything), reason: bad);
      }
      await db.customStatement("UPDATE card_people_state SET observation_id='x',card_revision=1,source='day_people',observed_generation=1 WHERE card_id='c2'");
      expect(await db.customSelect('PRAGMA foreign_key_check').get(), isEmpty);
    } finally { await db.close(); }
  });

  // v14 的样例：c1 识别过（有小张），c2、c3 没有；加上各种要收尾或要挡住的旧数据
  Future<void> fillV14(v14.DatabaseAtV14 old) async {
    for (final statement in legacySampleSql.split(';\n').where((s) => s.trim().isNotEmpty)) { await old.customStatement(statement); }
    Future<void> pending(String id, {String kind = 'new_person', String card = 'c1', int revision = 1, int generation = 1, String payload = '{"alias":"小张","generation":1}', String state = 'open'}) =>
        old.customStatement('INSERT INTO pending_confirmations(id,kind,dedupe_key,card_id,card_revision,generation,payload_json,state,created_utc_ms,resolved_utc_ms) '
            'VALUES (?,?,?,?,?,?,?,?,1,?)', [id, kind, 'key:$id', card, revision, generation, payload, state, state == 'open' ? null : 2]);
    for (final sql in [
      "INSERT INTO analysis_runs(id,card_id,card_revision,generation,config_hash,content_sha256,outcome,stages_json,started_utc_ms) VALUES "
          "('r0','c1',1,1,'h','h','done','{}',1),('r','c1',1,1,'h','h','done','{}',2)",
      r'''INSERT INTO run_outputs(run_id,stage,payload_json) VALUES
          ('r','extract','{"segments":[{"text":"晚上跟小张吃饭"}],"people":[{"ref":"p","surface":"小张","descriptor":""}],"events":[{"segment":0,"mentions":[{"person":"p","role":"participant","spans":[[3,5]]}]}],"milestones":[],"relations":[]}'),
          ('r','time','{"events":[{"segment":0,"mentions":[]}]}')''',
      "UPDATE cards SET current_run_id='r', projection_revision=1 WHERE id='c1'",
      "INSERT INTO event_identities VALUES ('e','c1',1,0,7,'晚上跟小张吃饭','','','active',1)",
      "INSERT INTO events(event_key,card_id,source_revision,source_run_id,ordinal,span_start,span_end,summary,tense,occurs_precision,occurs_status,occurs_source,sort_utc_ms) "
          "VALUES ('e','c1',1,'r',0,0,7,'朋友聚餐','past','unknown','none','default_input',1)",
      "INSERT INTO card_people(id,card_id,card_revision,run_id,segment,segment_start,segment_end,evidence_key,person_id,role,surface,source,selectors,spans_json) "
          "VALUES ('cp','c1',1,'r',0,0,7,'e','p1','participant','小张','ai','[\"alias:小张\"]','[[3,5]]')",
      "INSERT INTO people(id,display_name,palette_id,confirmed_utc_ms) VALUES ('p2','若溪',1,1)",
      "INSERT INTO fact_identities VALUES ('f1','relation','c1','sig1','active',1),('f2','milestone','c1','sig2','active',1),('f3','relation','c1','sig3','active',1)",
      "INSERT INTO relations(fact_key,a_person_id,b_person_id,kind,directed,period,basis,source_event_key) VALUES ('f1','p1','p2','friend',0,'current','explicit','e')",
      "INSERT INTO milestones(fact_key,title,status,source_event_key) VALUES ('f2','搬家','candidate','e')",
      "INSERT INTO milestone_people(fact_key,person_id) VALUES ('f2','p1')",
      "INSERT INTO candidate_relations(id,fact_key,source_event_key,a_ref,b_ref,kind,directed,period,basis) VALUES ('cr','f3','e','a','b','friend',0,'current','explicit')",
      "INSERT INTO processing_jobs(id,kind,subject_id,idempotency_key,state,created_utc_ms) VALUES "
          "('jq','analyze_card','c2','analyze:c2:1','queued',4),('jd','analyze_card','c1','analyze:c1:1','done',4),('jp','person_info','p1','info:p1','queued',4)",
      "INSERT INTO person_resolution_suggestions(id,card_id,pending_key,source_run_id,context_hash,kind,choice,p,model,created_utc_ms) VALUES "
          "('s1','c1','k','r','h','fold','G',0.5,'m',1),('s2','c1','k','r0','h','fold','G',0.5,'m',1)",
      "INSERT INTO search_index(kind,owner_id,title,body,title_raw,body_raw,doc_key) VALUES ('event','e','x','x','x','x','doce')",
    ]) {
      await old.customStatement(sql);
    }
    await pending('ok');
    await pending('choice', kind: 'person_choice');
    await pending('done', state: 'accepted', payload: '坏的 JSON');
    for (final (id, payload) in [('bad', '坏的 JSON'), ('array', '[]'), ('text', '"x"')]) {
      await pending(id, payload: payload);
    }
    await pending('generation', generation: 2);
    await pending('revision', revision: 2);
    await pending('unseen', card: 'c2');
    await pending('occasion', kind: 'occasion');
    await pending('time', kind: 'time');
  }

  test('v14 升级 v15：写入认人来源与关系、换标识列，收尾旧任务、待确认、认人建议和搜索；坏数据不会让升级失败；之后写卡、改卡、删卡、搜索照常', () async {
    final verifier = SchemaVerifier(GeneratedHelper()), schema = await verifier.schemaAt(14);
    final old = v14.DatabaseAtV14(schema.newConnection());
    await fillV14(old);
    expect(await old.customSelect("SELECT 1 FROM search_dirty WHERE kind='event'").get(), isNotEmpty, reason: 'v14 的触发器还会登记 event 脏项');
    final pendingBefore = {for (final r in await tableRows(old, 'pending_confirmations')) r['id']: r};
    const touched = {'card_people', 'person_resolution_suggestions', 'pending_confirmations', 'processing_jobs', 'user_relations', 'milestones',
      'milestone_people', 'relations', 'candidate_relations', 'card_people_state', 'card_person_refs', 'card_person_occurrences', 'card_person_segments'};
    final tables = [for (final t in await keptTables(old)) if (!touched.contains(t)) t], before = {for (final t in tables) t: await tableRows(old, t)};
    await old.close();
    final clock = FakeClock(DateTime.utc(2025, 11, 18, 4).millisecondsSinceEpoch); // c1、c2 是 4 天前的卡
    final db = assembledDb(schema.newConnection(), clock: clock);
    try {
      await verifier.migrateAndValidate(db, 15); // 表、索引、触发器与新装一致
      for (final t in tables) { expect(await tableRows(db, t), before[t], reason: t); }
      Future<List<Map<String, Object?>>> select(String sql) async => [for (final r in await db.customSelect(sql).get()) r.data];

      expect(await select('SELECT card_id,generation,observed_generation,observation_id,card_revision,source,paused,failures FROM card_people_state ORDER BY card_id'), [
        {'card_id': 'c1', 'generation': 1, 'observed_generation': 1, 'observation_id': 'r', 'card_revision': 1, 'source': 'legacy', 'paused': 0, 'failures': 0},
        for (final c in ['c2', 'c3'])
          {'card_id': c, 'generation': 1, 'observed_generation': null, 'observation_id': null, 'card_revision': null, 'source': null, 'paused': 0, 'failures': 0},
      ]);
      expect(await select('SELECT ref,surface,alias_norm FROM card_person_refs'), [{'ref': 'p', 'surface': '小张', 'alias_norm': '小张'}]);
      expect(await select('SELECT segment,segment_start,segment_end,evidence_key FROM card_person_segments'),
          [{'segment': 0, 'segment_start': 0, 'segment_end': 7, 'evidence_key': 'e'}]);
      expect(await select('SELECT id,observation_id,person_id FROM card_people'), [{'id': 'cp', 'observation_id': 'r', 'person_id': 'p1'}]);

      expect(await select('SELECT a_person_id,b_person_id,kind,period,state,created_utc_ms,origin_command_id,label FROM user_relations'), [
        {'a_person_id': 'p1', 'b_person_id': 'p2', 'kind': 'friend', 'period': 'current', 'state': 'active', 'created_utc_ms': clock.ms, 'origin_command_id': null, 'label': null},
      ]);
      for (final t in ['milestone_people', 'milestones', 'relations', 'candidate_relations']) { expect(await tableRows(db, t), isEmpty, reason: t); }

      expect(await select('SELECT id,state,lease_token,lease_until_utc_ms,last_error_class FROM processing_jobs ORDER BY id'), [
        {'id': 'j1', 'state': 'cancelled', 'lease_token': null, 'lease_until_utc_ms': null, 'last_error_class': 'extraction_retired'},
        {'id': 'jd', 'state': 'done', 'lease_token': null, 'lease_until_utc_ms': null, 'last_error_class': null},
        {'id': 'jp', 'state': 'queued', 'lease_token': null, 'lease_until_utc_ms': null, 'last_error_class': null},
        {'id': 'jq', 'state': 'cancelled', 'lease_token': null, 'lease_until_utc_ms': null, 'last_error_class': 'extraction_retired'},
      ]);

      final pending = {for (final r in await tableRows(db, 'pending_confirmations')) r['id']: r};
      for (final id in ['ok', 'choice']) {
        expect(pending[id], {...pendingBefore[id]!, 'payload_json': '{"alias":"小张","generation":1,"observation_id":"r"}'}, reason: id);
      }
      expect(pending['done'], pendingBefore['done'], reason: '处理过的不动，内容坏了也不影响升级');
      for (final id in ['bad', 'array', 'text', 'generation', 'revision', 'unseen', 'occasion', 'time']) {
        expect(pending[id], {...pendingBefore[id]!, 'state': 'expired', 'resolved_utc_ms': clock.ms}, reason: id);
      }
      expect(await select('SELECT id,observation_id,generation FROM person_resolution_suggestions'), [{'id': 's1', 'observation_id': 'r', 'generation': 1}],
          reason: '只留下来自当前观察的建议');
      expect(await select("SELECT 1 FROM search_index WHERE kind='event' UNION ALL SELECT 1 FROM search_dirty WHERE kind='event'"), isEmpty);
      expect(await select("SELECT name FROM sqlite_master WHERE type='trigger' AND (name GLOB 'search_dirty_event*' OR (name GLOB 'search_dirty_cards*' AND sql LIKE '%events%'))"), isEmpty);
      expect(await select('PRAGMA foreign_key_check'), isEmpty);
    } finally { await db.close(); }

    // 接着升到当前版本再真实写入（用户的库会一路升上来；v18 起 cards 没有识别列）：卡片触发器不再登记事件，提交前的索引钩子照常
    final current = assembledDb(schema.newConnection(), clock: clock);
    try {
      final db = current;
      Future<List<Map<String, Object?>>> select(String sql) async => [for (final r in await db.customSelect(sql).get()) r.data];
      final s = assembledStore(db, clock), cards = cardCommands(s);
      Future<List<String>> found(String q) async => [for (final hit in await searchIndex(s, q, kinds: {'card'})) hit.id];
      final id = await cards.writeCard('周末去爬山', autoAnalyze: false);
      expect(await found('爬山'), [id]);
      await db.customStatement("DELETE FROM card_revisions WHERE card_id='c1'"); // 样例给还在第 1 版的 c1 造了第 1 版归档，真实数据不会有
      await cards.editCard('c1', '晚上跟小张去游泳', expectedRevision: 1);
      expect([await found('游泳'), await found('吃饭')], [['c1'], isEmpty]);
      await cards.deleteCard('c1');
      expect(await found('游泳'), isEmpty);
      expect(await select("SELECT 1 FROM search_dirty WHERE kind='event'"), isEmpty);
    } finally { await current.close(); }
  });

  test('v15 已写入新数据、换完列、清空旧结果之后失败：表结构、数据、触发器、版本号全部回到 v14；排除原因后能升级', () async {
    final verifier = SchemaVerifier(GeneratedHelper()), schema = await verifier.schemaAt(14);
    final old = v14.DatabaseAtV14(schema.newConnection());
    await fillV14(old);
    final raw = schema.rawDatabase;
    // 最后一步按新定义建搜索触发器，缺 person_aliases 表就会失败（那时新表已写、两张表已重建、旧结果已清空）
    final aliases = [for (final r in raw.select("SELECT sql FROM sqlite_master WHERE tbl_name='person_aliases' AND sql IS NOT NULL ORDER BY type='table' DESC")) r['sql'] as String];
    final aliasRows = await tableRows(old, 'person_aliases');
    raw.execute('DROP TABLE person_aliases');
    List<String> objects() => [for (final r in raw.select('SELECT type, name, sql FROM sqlite_master ORDER BY type, name')) '${r['type']}|${r['name']}|${r['sql']}'];
    final tables = await keptTables(old), before = {for (final t in tables) t: await tableRows(old, t)}, master = objects();
    await old.close();

    final failed = assembledDb(schema.newConnection());
    await expectLater(failed.customSelect('SELECT 1').get(), throwsA(predicate((e) => '$e'.contains('person_aliases'))));
    await failed.close();
    expect(raw.select('PRAGMA user_version').single.columnAt(0), 14);
    expect(objects(), master, reason: '表、索引、触发器与失败前逐条相同');
    final again = v14.DatabaseAtV14(schema.newConnection());
    for (final t in tables) { expect(await tableRows(again, t), before[t], reason: t); }
    await again.close();

    for (final sql in aliases) { raw.execute(sql); }
    for (final r in aliasRows) {
      raw.execute('INSERT INTO person_aliases (${r.keys.join(',')}) VALUES (${List.filled(r.length, '?').join(',')})', r.values.toList());
    }
    final db = assembledDb(schema.newConnection());
    try {
      expect((await db.customSelect("SELECT observation_id FROM card_people_state WHERE card_id='c1'").getSingle()).data['observation_id'], 'r');
      expect(await tableRows(db, 'person_aliases'), aliasRows);
      expect((await db.customSelect('PRAGMA user_version').getSingle()).data.values.single, AppDb.currentSchemaVersion);
      expect(await db.customSelect('PRAGMA foreign_key_check').get(), isEmpty);
    } finally { await db.close(); }
  });

  test('v13 已重建两张引用表、删掉六张旧表之后失败：表结构、数据、触发器、版本号全部回到 v12；排除原因后能升级', () async {
    final verifier = SchemaVerifier(GeneratedHelper()), schema = await verifier.schemaAt(12);
    final old = v12.DatabaseAtV12(schema.newConnection());
    for (final statement in legacySampleSql.split(';\n').where((s) => s.trim().isNotEmpty)) { await old.customStatement(statement); }
    for (final sql in [
      "INSERT INTO threads(id,title,status,created_utc_ms) VALUES ('t','朋友聚餐','active',1)",
      "INSERT INTO thread_aliases VALUES ('a','t','饭局','饭局',1)",
      "INSERT INTO user_overrides(id,card_id,base_revision,target_kind,thread_id,operation,value_json,created_utc_ms) VALUES "
          "('o1','c1',1,'thread_link','t','set','{\"state\":\"linked\"}',1)",
      "INSERT INTO pending_confirmations(id,kind,dedupe_key,thread_id,payload_json,state,created_utc_ms,resolved_utc_ms) VALUES ('p1','checkin','checkin:t','t','{}','expired',4,5)",
    ]) {
      await old.customStatement(sql);
    }
    final raw = schema.rawDatabase;
    // 最后一步按新定义建触发器，缺 person_aliases 表就会失败（那时两张引用表已重建、六张旧表已删）
    final aliases = [for (final r in raw.select("SELECT sql FROM sqlite_master WHERE tbl_name='person_aliases' AND sql IS NOT NULL ORDER BY type='table' DESC")) r['sql'] as String];
    final aliasRows = await tableRows(old, 'person_aliases');
    raw.execute('DROP TABLE person_aliases');
    List<String> objects() => [for (final r in raw.select('SELECT type, name, sql FROM sqlite_master ORDER BY type, name')) '${r['type']}|${r['name']}|${r['sql']}'];
    final tables = await keptTables(old), before = {for (final t in tables) t: await tableRows(old, t)}, master = objects();
    expect(tables, containsAll(threadTableNames));
    await old.close();

    final failed = assembledDb(schema.newConnection());
    await expectLater(failed.customSelect('SELECT 1').get(), throwsA(predicate((e) => '$e'.contains('person_aliases'))));
    await failed.close();
    expect(raw.select('PRAGMA user_version').single.columnAt(0), 12);
    expect(objects(), master, reason: '表、索引、触发器与失败前逐条相同');
    final again = v12.DatabaseAtV12(schema.newConnection());
    for (final t in tables) { expect(await tableRows(again, t), before[t], reason: t); }
    await again.close();

    for (final sql in aliases) { raw.execute(sql); }
    for (final r in aliasRows) {
      raw.execute('INSERT INTO person_aliases (${r.keys.join(',')}) VALUES (${List.filled(r.length, '?').join(',')})', r.values.toList());
    }
    final db = assembledDb(schema.newConnection());
    try {
      expect(await threadObjects(db), isEmpty);
      expect(await tableRows(db, 'person_aliases'), aliasRows);
      expect((await db.customSelect('PRAGMA user_version').getSingle()).data.values.single, AppDb.currentSchemaVersion);
      expect(await db.customSelect('PRAGMA foreign_key_check').get(), isEmpty);
    } finally { await db.close(); }
  });

  test('升级到一半失败：整条升级链回到升级前（版本号、表、数据都不变）；排除原因后重新打开能完整升级', () async {
    final verifier = SchemaVerifier(GeneratedHelper()), schema = await verifier.schemaAt(10);
    final old = v10.DatabaseAtV10(schema.newConnection());
    for (final statement in legacySampleSql.split(';\n').where((s) => s.trim().isNotEmpty)) { await old.customStatement(statement); }
    for (final sql in [
      "INSERT INTO threads(id,title,status,created_utc_ms) VALUES ('t','朋友聚餐','active',1)",
      "INSERT INTO processing_jobs(id,kind,subject_id,idempotency_key,state,created_utc_ms) VALUES ('js','suggest_threads','day','suggest:day','queued',3)",
      // v10 → v11 已建表、v11 → v12 已写入大事之后，取消事件线任务时失败（相当于这时 App 被杀掉）
      "CREATE TRIGGER fail_upgrade BEFORE UPDATE ON processing_jobs WHEN NEW.last_error_class='threads_retired' BEGIN SELECT RAISE(ABORT,'stop here'); END",
    ]) {
      await old.customStatement(sql);
    }
    final tables = await keptTables(old), before = {for (final t in tables) t: await tableRows(old, t)};
    await old.close();

    final failed = assembledDb(schema.newConnection());
    await expectLater(failed.customSelect('SELECT 1').get(), throwsA(predicate((e) => '$e'.contains('stop here'))));
    await failed.close();
    final raw = schema.rawDatabase;
    expect(raw.select('PRAGMA user_version').single.columnAt(0), 10);
    expect(raw.select("SELECT name FROM sqlite_master WHERE name IN ('big_events','card_event_links')"), isEmpty);

    final again = v10.DatabaseAtV10(schema.newConnection());
    for (final t in tables) { expect(await tableRows(again, t), before[t], reason: t); }
    await again.customStatement('DROP TRIGGER fail_upgrade');
    await again.close();
    final db = assembledDb(schema.newConnection());
    try {
      expect([for (final r in await db.customSelect('SELECT legacy_thread_id, name FROM big_events').get()) r.data],
          [{'legacy_thread_id': 't', 'name': '朋友聚餐'}]);
      expect(await threadObjects(db), isEmpty);
      expect((await db.customSelect('PRAGMA user_version').getSingle()).data.values.single, AppDb.currentSchemaVersion);
      expect((await db.customSelect('PRAGMA foreign_keys').getSingle()).data.values.single, 1);
    } finally { await db.close(); }
  });

  // 时间块（docs/time-blocks-plan §2.1）：预设分类只在建库和升级到 v5 时写一次
  Future<List<String>> presets(AppDb db) async =>
      [for (final r in await db.customSelect('SELECT preset_key FROM time_categories WHERE deleted_utc_ms IS NULL ORDER BY sort_order').get()) r.data['preset_key'] as String];
  const keys = ['work', 'study', 'sport', 'rest', 'social', 'commute', 'fun', 'chores'];

  test('v4 升级到当前版本：v5 建出时间块两张表与索引，写入 8 个预设分类，旧数据不动', () async {
    final verifier = SchemaVerifier(GeneratedHelper()), schema = await verifier.schemaAt(4);
    final old = v4.DatabaseAtV4(schema.newConnection());
    await old.customStatement("INSERT INTO settings (name, value_json) VALUES ('day_boundary_min', '240')");
    await old.close();
    final db = assembledDb(schema.newConnection());
    try {
      await verifier.migrateAndValidate(db, 6);
      expect(await presets(db), keys);
      expect((await db.customSelect("SELECT value_json FROM settings WHERE name='day_boundary_min'").get()).single.data['value_json'], '240');
    } finally { await db.close(); }
  });

  test('v20 升级 v21：想法与时间块的表删掉（数据不迁移）；event_days 接过每天的改动标记与成功指纹；想法任务、相关设置清掉；任务种类可用 day_events', () async {
    final verifier = SchemaVerifier(GeneratedHelper()), schema = await verifier.schemaAt(20);
    final old = v20.DatabaseAtV20(schema.newConnection());
    await old.customStatement('INSERT INTO thought_days (logical_date, dirty_utc_ms, done_hash, done_utc_ms, candidates, prompt_version, model) VALUES '
        "('2026-12-01', NULL, 'h1', 5, 2, 'day_thoughts_v2', 'm'), ('2026-12-02', 7, NULL, NULL, NULL, NULL, NULL)");
    await old.customStatement('INSERT INTO processing_jobs (id,kind,subject_id,idempotency_key,state,created_utc_ms) VALUES '
        "('j1','day_thoughts','2026-12-02','day_thoughts:2026-12-02','queued',1), ('j2','day_summary','2026-12-02','day_summary:2026-12-02','queued',1)");
    await old.customStatement("INSERT INTO settings (name, value_json) VALUES ('day_thoughts_model', '\"x\"'), ('time_timer', '{}'), "
        "('time_category_max_min', '{}'), ('resurface_notify_on', 'true'), ('day_thoughts_requests:2026-12-02', '3'), ('day_boundary_min', '240')");
    await old.close();
    final db = assembledDb(schema.newConnection());
    try {
      await verifier.migrateAndValidate(db, 21);
      Future<List<Map<String, Object?>>> q(String sql) async => [for (final r in await db.customSelect(sql).get()) r.data];
      expect(await q('SELECT * FROM event_days ORDER BY logical_date'), [
        {'logical_date': '2026-12-01', 'dirty_utc_ms': null, 'done_hash': 'h1', 'done_utc_ms': 5, 'prompt_version': 'day_thoughts_v2', 'model': 'm'},
        {'logical_date': '2026-12-02', 'dirty_utc_ms': 7, 'done_hash': null, 'done_utc_ms': null, 'prompt_version': null, 'model': null},
      ]);
      expect(await q('SELECT id FROM processing_jobs'), [{'id': 'j2'}]);
      final names = {for (final r in await q('SELECT name FROM settings')) r['name']};
      expect(names, contains('day_boundary_min'));
      expect(names.intersection({'day_thoughts_model', 'time_timer', 'time_category_max_min', 'resurface_notify_on', 'day_thoughts_requests:2026-12-02'}), isEmpty);
      expect(await q("SELECT name FROM sqlite_master WHERE name GLOB 'thought*' OR name GLOB 'time_*' OR name GLOB 'resurface*'"), isEmpty);
      await db.customStatement("INSERT INTO processing_jobs (id,kind,subject_id,idempotency_key,state,created_utc_ms) "
          "VALUES ('j3','day_events','2026-12-02','day_events:2026-12-02','queued',2)");
      expect(await db.customSelect('PRAGMA foreign_key_check').get(), isEmpty);
    } finally { await db.close(); }
  });

  test('v21 升级 v22：建出关系网与画像四张空表；任务种类可用 day_relations、person_portrait；旧任务与数据原样', () async {
    final verifier = SchemaVerifier(GeneratedHelper()), schema = await verifier.schemaAt(21);
    final old = v21.DatabaseAtV21(schema.newConnection());
    await old.customStatement('INSERT INTO processing_jobs (id,kind,subject_id,idempotency_key,state,created_utc_ms) VALUES '
        "('j1','day_events','2026-12-02','day_events:2026-12-02','queued',1)");
    await old.close();
    final db = assembledDb(schema.newConnection());
    try {
      await verifier.migrateAndValidate(db, 22);
      Future<List<Map<String, Object?>>> q(String sql) async => [for (final r in await db.customSelect(sql).get()) r.data];
      expect(await q('SELECT id, kind, state FROM processing_jobs'), [{'id': 'j1', 'kind': 'day_events', 'state': 'queued'}]);
      for (final t in const ['ai_relations', 'relation_days', 'person_portraits', 'portrait_revocations']) {
        expect(await q('SELECT * FROM $t'), isEmpty, reason: t);
      }
      await db.customStatement("INSERT INTO processing_jobs (id,kind,subject_id,idempotency_key,state,created_utc_ms) "
          "VALUES ('j2','day_relations','2026-12-02','day_relations:2026-12-02','queued',2), ('j3','person_portrait','p','person_portrait:p','queued',2)");
      expect(await db.customSelect('PRAGMA foreign_key_check').get(), isEmpty);
    } finally { await db.close(); }
  });

  test('v22 升级 v23：证据加分类与指代两列（旧行 none / 空）、提及加模型提示一列、建出按对核对的空表；任务种类可用 relation_reconcile', () async {
    final verifier = SchemaVerifier(GeneratedHelper()), schema = await verifier.schemaAt(22);
    final old = v22.DatabaseAtV22(schema.newConnection());
    await old.customStatement("INSERT INTO people (id, display_name, palette_id, is_self, confirmed_utc_ms) VALUES ('pa','小张',1,0,1), ('pb','老王',2,0,1)");
    await old.customStatement("INSERT INTO cards (id, content, input_utc_ms, input_tz, input_offset_min, record_date, day_boundary_min, created_utc_ms, updated_utc_ms) "
        "VALUES ('c1','小张和老王吃饭',1,'Asia/Shanghai',480,'2026-12-02',240,1,1)");
    await old.customStatement("INSERT INTO ai_relations (id,logical_date,card_id,a_person_id,b_person_id,type,label,polarity,directed,quote,created_utc_ms) "
        "VALUES ('e1','2026-12-02','c1','pa','pb','interaction','饭友','positive',0,'吃饭',1)");
    await old.customStatement('INSERT INTO processing_jobs (id,kind,subject_id,idempotency_key,state,created_utc_ms) VALUES '
        "('j1','day_relations','2026-12-02','day_relations:2026-12-02','queued',1)");
    await old.close();
    final db = assembledDb(schema.newConnection());
    try {
      await verifier.migrateAndValidate(db, 23);
      Future<List<Map<String, Object?>>> q(String sql) async => [for (final r in await db.customSelect(sql).get()) r.data];
      expect(await q('SELECT id, label, category, resolve FROM ai_relations'), [{'id': 'e1', 'label': '饭友', 'category': 'none', 'resolve': ''}]);
      expect(await q('SELECT id, kind, state FROM processing_jobs'), [{'id': 'j1', 'kind': 'day_relations', 'state': 'queued'}]);
      expect(await q('SELECT * FROM relation_beliefs'), isEmpty);
      expect([for (final r in await q('PRAGMA table_info(card_person_refs)')) r['name']], contains('hint_person_id'));
      await db.customStatement("INSERT INTO processing_jobs (id,kind,subject_id,idempotency_key,state,created_utc_ms) "
          "VALUES ('j2','relation_reconcile','pa|pb','relation_reconcile:pa|pb','queued',2)");
      expect(await db.customSelect('PRAGMA foreign_key_check').get(), isEmpty);
    } finally { await db.close(); }
  });

  test('v23 升级 v24：按对核对的结论加 votes_json（旧结论记成"[]"，照旧算定了的）', () async {
    final verifier = SchemaVerifier(GeneratedHelper()), schema = await verifier.schemaAt(23);
    final old = v23.DatabaseAtV23(schema.newConnection());
    await old.customStatement("INSERT INTO people (id, display_name, palette_id, is_self, confirmed_utc_ms) VALUES ('pa','小张',1,0,1), ('pb','老王',2,0,1)");
    await old.customStatement("INSERT INTO relation_beliefs (pair_key,a_person_id,b_person_id,label,category,basis,status,confidence,supported_json,rejected_json,"
        "summary,source_hash,generated_utc_ms,model,prompt_version) VALUES ('pa|pb','pa','pb','同门','lab','stated','current','medium','[]','[]','','h',1,'m','v')");
    await old.close();
    final db = assembledDb(schema.newConnection());
    try {
      await verifier.migrateAndValidate(db, 24);
      expect([for (final r in await db.customSelect('SELECT pair_key, label, votes_json FROM relation_beliefs').get()) r.data],
          [{'pair_key': 'pa|pb', 'label': '同门', 'votes_json': '[]'}]);
    } finally { await db.close(); }
  });

  test('v24 升级 v25：看法加录入时间（旧的一条为空，读时按保存时间算）；建出代词、资料线索、代词进度与聊天的空表；任务种类可用 day_pronouns', () async {
    final verifier = SchemaVerifier(GeneratedHelper()), schema = await verifier.schemaAt(24);
    final old = v24.DatabaseAtV24(schema.newConnection());
    await old.customStatement("INSERT INTO people (id, display_name, palette_id, is_self, confirmed_utc_ms) VALUES ('pa','小张',1,0,1)");
    await old.customStatement("INSERT INTO person_notes (id, person_id, text, created_utc_ms) VALUES ('n1','pa','做事踏实',5)");
    await old.close();
    final db = assembledDb(schema.newConnection());
    try {
      await verifier.migrateAndValidate(db, 25);
      expect([for (final r in await db.customSelect('SELECT id, text, input_utc_ms, input_tz FROM person_notes').get()) r.data],
          [{'id': 'n1', 'text': '做事踏实', 'input_utc_ms': null, 'input_tz': null}]);
      for (final table in ['card_pronouns', 'card_person_profile', 'pronoun_days', 'person_chats', 'person_chat_turns', 'person_chat_notes', 'person_chat_summaries']) {
        expect(await db.customSelect('SELECT * FROM $table').get(), isEmpty, reason: table);
      }
      await db.customStatement("INSERT INTO processing_jobs (id,kind,subject_id,idempotency_key,state,created_utc_ms) "
          "VALUES ('j1','day_pronouns','2026-12-19','day_pronouns:2026-12-19','queued',1)");
      expect(await db.customSelect('PRAGMA foreign_key_check').get(), isEmpty);
    } finally { await db.close(); }
  });

  test('v25 升级 v26：卡片加原话两列（旧卡为空），建出校对记录和听错过的写法两张空表', () async {
    final verifier = SchemaVerifier(GeneratedHelper()), schema = await verifier.schemaAt(25);
    final old = v25.DatabaseAtV25(schema.newConnection());
    await old.customStatement("INSERT INTO cards (id, content, revision, input_utc_ms, input_tz, input_offset_min, day_boundary_min, record_date, created_utc_ms, updated_utc_ms) "
        "VALUES ('c1','陈野来了。',2,1,'Asia/Shanghai',480,240,'2026-12-20',1,1)");
    await old.close();
    final db = assembledDb(schema.newConnection());
    try {
      await verifier.migrateAndValidate(db, 26);
      expect([for (final r in await db.customSelect('SELECT id, content, revision, heard, heard_revision FROM cards').get()) r.data],
          [{'id': 'c1', 'content': '陈野来了。', 'revision': 2, 'heard': null, 'heard_revision': null}]);
      for (final table in ['card_fixes', 'heard_forms']) {
        expect(await db.customSelect('SELECT * FROM $table').get(), isEmpty, reason: table);
      }
    } finally { await db.close(); }
  });

  test('v26 升级 v27：建出每天读一遍和来龙去脉的表，用户划掉过的证据搬成划掉的记录（和"我"的不搬），旧的关系表删掉；分组加互相叫什么；旧任务留着', () async {
    final verifier = SchemaVerifier(GeneratedHelper()), schema = await verifier.schemaAt(26);
    final old = v26.DatabaseAtV26(schema.newConnection());
    for (final sql in [
      "INSERT INTO cards (id, content, revision, input_utc_ms, input_tz, input_offset_min, day_boundary_min, record_date, created_utc_ms, updated_utc_ms) "
          "VALUES ('c1','程野来了。',1,1,'Asia/Shanghai',480,240,'2026-12-20',1,1)",
      "INSERT INTO people (id, display_name, palette_id, is_self, confirmed_utc_ms) VALUES ('me','我',0,1,1), ('pa','程野',1,0,1), ('pb','周航',2,0,1)",
      "INSERT INTO ai_relations (id, logical_date, card_id, a_person_id, b_person_id, type, label, polarity, directed, quote, revoked_utc_ms, created_utc_ms) VALUES "
          "('e1','2026-12-20','c1','pa','pb','interaction','借钱','negative',1,'程野来了',7,5), ('e2','2026-12-20','c1','pa','pb','interaction','吵架','negative',0,'程野来了',NULL,5), "
          "('e3','2026-12-20','c1','me','pa','interaction','见面','positive',0,'程野来了',7,5)",
      "INSERT INTO relation_beliefs (pair_key, a_person_id, b_person_id, label, category, basis, status, confidence, supported_json, rejected_json, summary, "
          "source_hash, generated_utc_ms, model, prompt_version) VALUES ('pa|pb','pa','pb','朋友','friend','stated','current','medium','[]','[]','','h',1,'m','v')",
      "INSERT INTO relation_days (logical_date, done_hash, done_utc_ms) VALUES ('2026-12-20','h',1)",
      "INSERT INTO person_groups (id, name, position, created_utc_ms) VALUES ('g1','书店',0,1)",
      "INSERT INTO processing_jobs (id, kind, subject_id, idempotency_key, state, created_utc_ms) VALUES ('j1','day_relations','2026-12-20','k','queued',1)",
    ]) {
      await old.customStatement(sql);
    }
    await old.close();
    final db = assembledDb(schema.newConnection());
    try {
      await verifier.migrateAndValidate(db, 27);
      Future<List<Map<String, Object?>>> all(String sql) async => [for (final r in await db.customSelect(sql).get()) r.data];
      expect(await all('SELECT id, card_id, about, a_person_id, b_person_id, label, text, how, quote, revoked_utc_ms FROM notes'),
          [{'id': 'e1', 'card_id': 'c1', 'about': 'pair', 'a_person_id': 'pa', 'b_person_id': 'pb', 'label': '借钱', 'text': '借钱', 'how': 'event', 'quote': '程野来了', 'revoked_utc_ms': 7}]);
      expect([await all('SELECT * FROM pair_stories'), await all('SELECT name, bond FROM person_groups'), await all('SELECT logical_date FROM relation_days'), await all('SELECT id FROM processing_jobs')],
          [isEmpty, [{'name': '书店', 'bond': ''}], [{'logical_date': '2026-12-20'}], [{'id': 'j1'}]]);
      expect(await all("SELECT name FROM sqlite_master WHERE name LIKE 'ai_relations%' OR name LIKE 'relation_beliefs%'"), isEmpty);
    } finally { await db.close(); }
  });

  test('v27 升级 v28：建出自画像和一路走来两张空表，别的不动', () async {
    final verifier = SchemaVerifier(GeneratedHelper()), schema = await verifier.schemaAt(27);
    final old = v27.DatabaseAtV27(schema.newConnection());
    await old.customStatement("INSERT INTO people (id, display_name, palette_id, is_self, confirmed_utc_ms) VALUES ('me','我',0,1,1)");
    await old.close();
    final db = assembledDb(schema.newConnection());
    try {
      await verifier.migrateAndValidate(db, 28);
      for (final (sql, n) in const [('SELECT 1 FROM self_portraits', 0), ('SELECT 1 FROM chapters', 0), ('SELECT 1 FROM people', 1)]) {
        expect(await db.customSelect(sql).get(), hasLength(n), reason: sql);
      }
    } finally { await db.close(); }
  });

  test('v28 升级 v29：建出重新整理、两个人之间说的话、和 AI 聊同路人三张空表；你标过的关系、资料别的不动', () async {
    final verifier = SchemaVerifier(GeneratedHelper()), schema = await verifier.schemaAt(28);
    final old = v28.DatabaseAtV28(schema.newConnection());
    await old.customStatement("INSERT INTO people (id, display_name, palette_id, is_self, confirmed_utc_ms) VALUES ('pa','程野',1,0,1), ('pb','周航',2,0,1)");
    await old.customStatement("INSERT INTO user_relations (relation_key, a_person_id, b_person_id, kind, directed, period, label, state, created_utc_ms) VALUES ('r1','pa','pb','other',0,'current','老朋友','active',1)");
    await old.close();
    final db = assembledDb(schema.newConnection());
    try {
      await verifier.migrateAndValidate(db, 29);
      for (final (sql, n) in const [('SELECT 1 FROM redo_days', 0), ('SELECT 1 FROM pair_words', 0), ('SELECT 1 FROM people_chat_turns', 0), ('SELECT 1 FROM user_relations', 1)]) {
        expect(await db.customSelect(sql).get(), hasLength(n), reason: sql);
      }
    } finally { await db.close(); }
  });

  test('v29 升级 v30：关于"我"的旧记录当成普通的事留着，两个人之间的、划掉过的原样；账本多了分量和细节；建出你答过的"他是谁"', () async {
    final verifier = SchemaVerifier(GeneratedHelper()), schema = await verifier.schemaAt(29);
    final old = v29.DatabaseAtV29(schema.newConnection());
    for (final sql in [
      "INSERT INTO cards (id, content, revision, input_utc_ms, input_tz, input_offset_min, day_boundary_min, record_date, created_utc_ms, updated_utc_ms) "
          "VALUES ('c1','程野来了。',1,1,'Asia/Shanghai',480,240,'2026-12-20',1,1)",
      "INSERT INTO people (id, display_name, palette_id, is_self, confirmed_utc_ms) VALUES ('pa','程野',1,0,1), ('pb','周航',2,0,1)",
      "INSERT INTO notes (id, logical_date, card_id, about, kind, text, quote, with_json, created_utc_ms) VALUES ('n1','2026-12-20','c1','me','feeling','你有点累','程野来了','[\"pa\"]',5)",
      "INSERT INTO notes (id, logical_date, card_id, about, a_person_id, b_person_id, label, text, how, quote, revoked_utc_ms, created_utc_ms) VALUES ('n2','2026-12-20','c1','pair','pa','pb','朋友','一起来的','event','程野来了',7,5)",
      "INSERT INTO relation_days (logical_date, done_hash, done_utc_ms) VALUES ('2026-12-20','h',1)",
    ]) {
      await old.customStatement(sql);
    }
    await old.close();
    final db = assembledDb(schema.newConnection());
    try {
      await verifier.migrateAndValidate(db, 30);
      Future<List<Map<String, Object?>>> all(String sql) async => [for (final r in await db.customSelect(sql).get()) r.data];
      expect(await all('SELECT id, about, a_person_id, label, text, weight, detail_json, revoked_utc_ms FROM notes ORDER BY id'), [
        {'id': 'n1', 'about': 'event', 'a_person_id': null, 'label': '', 'text': '你有点累', 'weight': 2, 'detail_json': '{}', 'revoked_utc_ms': null},
        {'id': 'n2', 'about': 'pair', 'a_person_id': 'pa', 'label': '朋友', 'text': '一起来的', 'weight': 2, 'detail_json': '{}', 'revoked_utc_ms': 7},
      ]);
      expect([await all('SELECT * FROM pronoun_answers'), await all('SELECT done_hash, dropped_json FROM relation_days')], [isEmpty, [{'done_hash': 'h', 'dropped_json': null}]]);
    } finally { await db.close(); }
  });
}
