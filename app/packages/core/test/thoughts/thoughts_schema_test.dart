// 想法四张表的约束（docs/thoughts-plan.md §3）：合法行能写，NULL / 负位置 / 非法区间 / 缺来源字段 / 非法状态与时间组合 / 重复都被拒；删卡级联与置空。
import 'package:drift/native.dart';
import 'package:sqlite3/sqlite3.dart' show SqliteException;
import 'package:test/test.dart';
import 'package:zizhuan_core/assembly/assembly.dart';
import 'package:zizhuan_core/infra/src/db/database.dart';

import '../support/sample.dart';

void main() {
  late AppDb db;
  setUp(() async {
    db = assembledDb(NativeDatabase.memory());
    for (final statement in sampleSql.split(';\n').where((s) => s.trim().isNotEmpty)) {
      await db.customStatement(statement);
    }
  });
  tearDown(() => db.close());

  Future<void> run(String sql) => db.customStatement(sql);
  Matcher get rejected => throwsA(isA<SqliteException>());

  const thoughtCols = 'id,logical_date,sort_utc_ms,source,card_id,origin_card_id,card_revision,span_start,span_end,origin_text,candidate_id,body,created_utc_ms,updated_utc_ms';
  String thought(String id, String source, String rest) => 'INSERT INTO thoughts ($thoughtCols) VALUES ($id,$source,$rest)';
  String candidate(String id, {String state = "'open'", String reason = 'NULL', String resolved = 'NULL', String span = '0,3', String card = "'c1'"}) =>
      'INSERT INTO thought_candidates (id,logical_date,card_id,card_revision,span_start,span_end,text_hash,state,invalid_reason,first_seen_utc_ms,resolved_utc_ms,job_hash) '
      "VALUES ('$id','2026-11-14',$card,1,$span,'h',$state,$reason,1,$resolved,'j')";

  test('合法行：直接写、手动划、AI 收下、候选、拒绝、每天结果', () async {
    await run(thought("'t1','2026-11-14',1", "'direct'", "NULL,NULL,NULL,NULL,NULL,NULL,NULL,'直接写的想法',1,1"));
    await run(thought("'t2','2026-11-14',1", "'card_manual'", "'c1','c1',1,0,3,'晚上跟',NULL,'晚上跟',1,1"));
    await run(candidate('k1'));
    await run(thought("'t3','2026-11-14',1", "'ai'", "'c1','c1',1,0,3,'晚上跟','k1','改过的正文',1,1"));
    await run("INSERT INTO thought_rejections (id,card_id,text_hash,created_utc_ms) VALUES ('r1','c1','h',1)");
    await run("INSERT INTO thought_days (logical_date,dirty_utc_ms) VALUES ('2026-11-14',5)");
    await run("INSERT INTO thought_days (logical_date,done_hash,done_utc_ms,candidates) VALUES ('2026-11-15','x',6,0)");
    expect((await db.customSelect('SELECT COUNT(*) AS n FROM thoughts').getSingle()).data['n'], 3);
  });

  test('想法的来源约束没有 NULL 漏洞', () async {
    // direct 不能带任何来源字段
    await expectLater(run(thought("'x','d',1", "'direct'", "'c1',NULL,NULL,NULL,NULL,NULL,NULL,'x',1,1")), rejected);
    await expectLater(run(thought("'x','d',1", "'direct'", "NULL,NULL,NULL,0,NULL,NULL,NULL,'x',1,1")), rejected);
    // 有来源的想法：位置、版本、原文缺一不可，位置要合法
    await expectLater(run(thought("'x','d',1", "'card_manual'", "'c1','c1',1,NULL,NULL,'晚',NULL,'x',1,1")), rejected);
    await expectLater(run(thought("'x','d',1", "'card_manual'", "'c1','c1',1,0,3,NULL,NULL,'x',1,1")), rejected);
    await expectLater(run(thought("'x','d',1", "'card_manual'", "'c1','c1',NULL,0,3,'晚',NULL,'x',1,1")), rejected);
    await expectLater(run(thought("'x','d',1", "'card_manual'", "'c1','c1',1,-1,3,'晚',NULL,'x',1,1")), rejected);
    await expectLater(run(thought("'x','d',1", "'card_manual'", "'c1','c1',1,3,3,'晚',NULL,'x',1,1")), rejected);
    await expectLater(run(thought("'x','d',1", "'card_manual'", "'c1','c1',0,0,3,'晚',NULL,'x',1,1")), rejected);
    await expectLater(run(thought("'x','d',1", "'card_manual'", "'c1',NULL,1,0,3,'晚',NULL,'x',1,1")), rejected);
    // 只有 AI 来源能挂候选；正文不能为空白；软删与清理时间成对
    await run(candidate('k1'));
    await expectLater(run(thought("'x','d',1", "'card_manual'", "'c1','c1',1,0,3,'晚',NULL,'x',1,1").replaceFirst("NULL,'x'", "'k1','x'")), rejected);
    await expectLater(run(thought("'x','d',1", "'direct'", "NULL,NULL,NULL,NULL,NULL,NULL,NULL,'  ',1,1")), rejected);
    await expectLater(run("INSERT INTO thoughts (id,logical_date,sort_utc_ms,source,body,created_utc_ms,updated_utc_ms,deleted_utc_ms) "
        "VALUES ('x','d',1,'direct','x',1,1,5)"), rejected);
    await expectLater(run("INSERT INTO thoughts (id,logical_date,sort_utc_ms,source,body,created_utc_ms,updated_utc_ms,resurface) "
        "VALUES ('x','d',1,'direct','x',1,1,'sometimes')"), rejected);
  });

  test('候选的状态、时间、区间与唯一性', () async {
    await expectLater(run(candidate('a', resolved: '5')), rejected); // open 不能有处理时间
    await expectLater(run(candidate('a', state: "'accepted'")), rejected); // 终态要有处理时间
    await expectLater(run(candidate('a', state: "'invalidated'", resolved: '5')), rejected); // 失效要写原因
    await expectLater(run(candidate('a', reason: "'edited'")), rejected); // 原因只给失效的
    await expectLater(run(candidate('a', state: "'invalidated'", reason: "'gone'", resolved: '5')), rejected);
    await expectLater(run(candidate('a', span: '-1,3')), rejected);
    await expectLater(run(candidate('a', span: '3,3')), rejected);
    await expectLater(run(candidate('a', card: "'missing'")), rejected); // 来源卡必须存在
    await run(candidate('a'));
    await expectLater(run(candidate('b')), rejected); // 同卡同区间只能有一条 open
    await run(candidate('b', state: "'rejected'", resolved: '5')); // 终态不占唯一
    await run(candidate('c', state: "'invalidated'", reason: "'deleted'", resolved: '5'));
  });

  test('拒绝记录：同卡同文只有一条生效；撤销后可以再拒', () async {
    await run("INSERT INTO thought_rejections (id,card_id,text_hash,created_utc_ms) VALUES ('r1','c1','h',1)");
    await expectLater(run("INSERT INTO thought_rejections (id,card_id,text_hash,created_utc_ms) VALUES ('r2','c1','h',2)"), rejected);
    await run("UPDATE thought_rejections SET revoked_utc_ms=3 WHERE id='r1'");
    await run("INSERT INTO thought_rejections (id,card_id,text_hash,created_utc_ms) VALUES ('r2','c1','h',4)");
  });

  test('每天结果：成功指纹与时间成对', () async {
    await expectLater(run("INSERT INTO thought_days (logical_date,done_hash) VALUES ('d','x')"), rejected);
    await expectLater(run("INSERT INTO thought_days (logical_date,done_utc_ms) VALUES ('d',1)"), rejected);
    await expectLater(run("INSERT INTO thought_days (logical_date,candidates) VALUES ('d',-1)"), rejected);
  });

  test('彻底删卡：候选与拒绝随卡删除，已收想法保留正文与来源 id，卡片与候选引用置空', () async {
    await run(candidate('k1'));
    await run(thought("'t1','2026-11-14',1", "'ai'", "'c1','c1',1,0,3,'晚上跟','k1','晚上跟',1,1"));
    await run(thought("'t2','2026-11-14',1", "'card_manual'", "'c1','c1',1,3,5,'小张',NULL,'小张',1,1"));
    await run("INSERT INTO thought_rejections (id,card_id,text_hash,created_utc_ms) VALUES ('r1','c1','h',1)");
    await run("DELETE FROM cards WHERE id='c1'");
    expect(await db.customSelect('SELECT * FROM thought_candidates').get(), isEmpty);
    expect(await db.customSelect('SELECT * FROM thought_rejections').get(), isEmpty);
    final rows = [for (final r in await db.customSelect('SELECT id, card_id, origin_card_id, candidate_id, body FROM thoughts ORDER BY id').get()) r.data];
    expect(rows, [
      {'id': 't1', 'card_id': null, 'origin_card_id': 'c1', 'candidate_id': null, 'body': '晚上跟'},
      {'id': 't2', 'card_id': null, 'origin_card_id': 'c1', 'candidate_id': null, 'body': '小张'},
    ]);
    expect(await db.customSelect('PRAGMA foreign_key_check').get(), isEmpty);
  });
}
