import 'dart:io';

import 'package:drift/native.dart';
import 'package:sqlite3/sqlite3.dart';
import 'package:test/test.dart';

import '../support/sample.dart';
import 'package:zizhuan_core/assembly/assembly.dart';

const _master =
    "SELECT type, name, sql FROM sqlite_master WHERE name NOT LIKE 'sqlite_%'";

String _norm(Object? sql) => '${sql ?? ''}'
    .replaceAll(RegExp(r'--[^\n]*'), '')
    .replaceAll('"', '')
    .replaceAll(RegExp(r'\s+'), ' ')
    .replaceAll(
      RegExp(' as ', caseSensitive: false),
      ' ',
    ) // 视图里的别名：Drift 输出 "FROM t AS x"，原文写 "FROM t x"，等价
    .replaceAllMapped(RegExp(r' ?([(),;=]) ?'), (m) => m[1]!)
    .trim()
    .toLowerCase();

Map<String, String> _byName(Iterable<Map<String, Object?>> rows) => {
  for (final r in rows) '${r['type']}:${r['name']}': _norm(r['sql']),
};

void main() {
  final schemaSql = File('../../../docs/schema/schema-v1.sql')
      .readAsStringSync();
  var currentSql = schemaSql
      .replaceFirst(
        "'suggest_threads','purge'",
        "'suggest_threads','purge','person_info','resolve_people','day_thoughts','day_people','caption_images','day_events','day_relations','person_portrait','relation_reconcile','day_pronouns'",
      )
      .replaceFirst(RegExp(r'CREATE TABLE embeddings \([\s\S]*?\);\s*'), '')
      .replaceFirst('  centroid BLOB,\n', '')
      .replaceFirst(
        "'day_summary','embed','suggest_threads'",
        "'day_summary','suggest_threads'",
      )
      // v9：mentions / mention_spans 删除（人物出现改读 card_people）
      .replaceFirst(RegExp(r'CREATE TABLE mentions \([\s\S]*?CREATE TABLE mention_spans \([\s\S]*?\);\s*'), '')
      // v13：删事件线的表（v2 的 thread_resolution_outputs 也在内），两张引用表只去掉外键
      .replaceFirst(RegExp(r'CREATE TABLE threads \([\s\S]*?CREATE INDEX thread_status_history_t ON [^\n]*\n'), '')
      .replaceFirst(RegExp(r'CREATE TABLE thread_event_links \([\s\S]*?CREATE UNIQUE INDEX one_linked_thread ON [^\n]*\n'), '')
      .replaceFirst(RegExp(r'CREATE TABLE thread_suggestions \([\s\S]*?\n\);\n'), '')
      .replaceAll('  thread_id TEXT REFERENCES threads(id),', '  thread_id TEXT,')
      // v18：删逐卡识别的旧表与视图；cards 去掉识别列，user_relations 去掉 replaces_fact_key，run_id 去掉外键（列保留）
      .replaceFirst(RegExp(r'  analysis_generation INTEGER[\s\S]*?\n  created_utc_ms'), '  created_utc_ms')
      .replaceFirst(RegExp(r'  replaces_fact_key TEXT[^\n]*\n'), '')
      .replaceAll('  run_id TEXT REFERENCES analysis_runs(id) ON DELETE SET NULL,', '  run_id TEXT,')
      .replaceFirst(RegExp(r'CREATE VIEW effective_relations AS[\s\S]*$'), '')
      // v19：只有图片的卡片，cards.content 可以为空
      .replaceFirst('  content TEXT NOT NULL CHECK (length(content) > 0),\n  input_utc_ms', '  content TEXT NOT NULL,\n  input_utc_ms')
      // v26：名字校对，cards 留原话和它的版本
      .replaceFirst('  purge_after_utc_ms INTEGER,\n', '  purge_after_utc_ms INTEGER,\n  heard TEXT,\n  heard_revision INTEGER,\n');
  for (final t in const ['event_identities', 'fact_identities', 'analysis_runs', 'run_outputs', 'user_overrides', 'events', 'temporal_mentions',
    'temporal_resolutions', 'milestones', 'milestone_people', 'relations', 'candidate_relations', 'occasion_groups', 'occasion_members']) {
    currentSql = currentSql
        .replaceFirst(RegExp('CREATE TABLE $t \\([\\s\\S]*?\\n\\);\\n'), '')
        .replaceAll(RegExp('CREATE (UNIQUE )?INDEX \\w+ ON $t\\b[^\\n]*\\n'), '');
  }
  final v3Sql = File('lib/people/src/db/person_profiles.drift')
      .readAsStringSync()
      .replaceAll(RegExp(r"import '[^']*schema\.drift';"), '');
  final u7Sql = File('lib/people/src/db/person_suggestions.drift')
      .readAsStringSync()
      .replaceAll(RegExp(r"import '[^']*schema\.drift';"), '');

  final v4Sql = File('lib/search/src/db/search.drift')
      .readAsStringSync()
      .replaceAll(RegExp(r"import '[^']*schema\.drift';"), '');

  final peopleSql = File('lib/people/src/db/person_resolution.drift').readAsStringSync().replaceAll(RegExp(r"import '[^']*schema\.drift';"), '');
  final timeSql = File('lib/time/src/db/big_events.drift').readAsStringSync(); // v11：大事；v21 删了时间块，加了挂大事任务的 event_days
  final cardPeopleSql = File('lib/people/src/db/card_people.drift').readAsStringSync().replaceAll(RegExp(r"import '[^']*schema\.drift';"), ''); // v7：人物纠正
  final cardPeopleSourceSql = File('lib/people/src/db/card_people_source.drift').readAsStringSync().replaceAll(RegExp(r"import '[^']*schema\.drift';"), '')
      .replaceAll(RegExp(r'\)\s+AS\s+\w+;'), ');'); // v14：认人来源（去掉 drift 的行类名语法）
  final avatarsSql = File('lib/people/src/db/avatars.drift').readAsStringSync(); // v20：头像
  final networkSql = File('lib/people/src/db/person_network.drift').readAsStringSync().replaceAll(RegExp(r"import '[^']*schema\.drift';"), ''); // v22：关系网与画像
  final chatSql = File('lib/people/src/db/person_chat.drift').readAsStringSync().replaceAll(RegExp(r"import '[^']*schema\.drift';"), ''); // v25：和 AI 聊聊 TA
  final fixesSql = File('lib/people/src/db/card_fixes.drift').readAsStringSync().replaceAll(RegExp(r"import '[^']*schema\.drift';"), '')
      .replaceAll(RegExp(r'\)\s+AS\s+\w+;'), ');'); // v26：校对记录、听错过的写法
  final selfSql = File('lib/people/src/db/self.drift').readAsStringSync().replaceAll(RegExp(r"import '[^']*schema\.drift';"), ''); // v28：自画像、一路走来
  final redoSql = File('lib/infra/src/db/redo.drift').readAsStringSync(); // v29：重新整理的日子
  final wordsSql = File('lib/people/src/db/pair_words.drift').readAsStringSync().replaceAll(RegExp(r"import '[^']*schema\.drift';"), '')
      .replaceAll(RegExp(r'\)\s+AS\s+\w+;'), ');'); // v29：两个人之间说的话、和 AI 聊同路人
  final imagesSql = File('lib/cards/src/db/card_images.drift').readAsStringSync().replaceAll(RegExp(r"import '[^']*schema\.drift';"), ''); // v19：卡片图片
  final daySql = File('lib/day/src/db/day_scenes.drift').readAsStringSync().replaceAll(RegExp(r"import '[^']*schema\.drift';"), '')
      .replaceAll(RegExp(r'\)\s+AS\s+\w+;'), ');'); // v10：全天整理 v2 条目（去掉 drift 的行类名语法）

  test('schema.drift 相对冻结v1仅扩展person_info，移除旧向量缓存与任务、人物提及和事件线的表', () {
    expect(
      _norm(File('lib/infra/src/db/schema.drift').readAsStringSync()),
      _norm(currentSql),
    );
  });

  test('Drift 建出的库与直接执行 DDL 的库一致（表、索引、视图、约束）', () async {
    final d = assembledDb(NativeDatabase.memory());
    final viaDrift = _byName(
      (await d.customSelect(_master).get()).map((r) => r.data),
    );
    await d.close();
    final raw = sqlite3.openInMemory()..execute(currentSql);
    expect(
      _byName(raw.select(_master)).keys.where((k) => k.startsWith('table:')),
      hasLength(16), // v18 删了逐卡识别的 14 张
    );
    raw.execute(v3Sql);
    raw.execute(u7Sql);
    raw.execute(v4Sql);
    raw.execute(peopleSql);
    raw.execute(timeSql);
    raw.execute(cardPeopleSql);
    raw.execute(cardPeopleSourceSql);
    raw.execute(daySql);
    raw.execute(imagesSql);
    raw.execute(avatarsSql);
    raw.execute(networkSql);
    raw.execute(chatSql);
    raw.execute(fixesSql);
    raw.execute(selfSql);
    raw.execute(redoSql);
    raw.execute(wordsSql);
    final viaRaw = _byName(raw.select(_master));
    raw.close();
    expect(viaDrift.keys.where((k) => k.startsWith('table:')), hasLength(71)); // v29：重新整理的日子、两个人之间说的话、和 AI 聊同路人三张；v28：自画像、一路走来两张；v26：校对记录、听错过的写法两张；v25：代词、资料线索、代词进度三张，聊天四张；v23：按对核对的结论一张；v22：关系网与画像四张；v21：删想法五张、时间块两张，加 event_days；v20：头像；v19：图片四张；v18：删逐卡识别 14 张；v17：回顾批次；v16：我的看法两张；v7：card_person_overrides；v8：card_people；v9：删 mentions / mention_spans；v10：day_* 五张；v11：大事两张；v13：删事件线六张；v14：认人来源与批次五张、整理等待一张
    expect(viaDrift.keys.toSet(), viaRaw.keys.toSet());
    final diffs = [
      for (final k in viaRaw.keys)
        if (viaDrift[k] != viaRaw[k])
          '$k\n  drift: ${viaDrift[k]}\n  ddl:   ${viaRaw[k]}',
    ];
    expect(diffs, isEmpty, reason: diffs.join('\n'));
  });

  test('Drift 连接上外键生效；彻底删卡只需 DELETE FROM cards', () async {
    final d = assembledDb(NativeDatabase.memory());
    for (final stmt
        in sampleSql.split(';\n').where((s) => s.trim().isNotEmpty)) {
      await d.customStatement(stmt);
    }
    await expectLater(
      d.customStatement(
        "INSERT INTO card_revisions VALUES ('nope',1,'x',1,'Asia/Shanghai',480,1)",
      ),
      throwsA(isA<SqliteException>()),
    );
    await d.customStatement("DELETE FROM cards WHERE id = 'c1'");
    final left = await d
        .customSelect(
          "SELECT (SELECT count(*) FROM card_revisions) + (SELECT count(*) FROM command_log) AS n, "
          "(SELECT origin_command_id FROM person_aliases WHERE id='a1') AS origin",
        )
        .getSingle();
    expect(left.data, {'n': 0, 'origin': null});
    await d.close();
  });
}
