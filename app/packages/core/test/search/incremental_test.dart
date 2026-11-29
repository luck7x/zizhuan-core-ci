import 'dart:async';
import 'dart:io';

import 'package:drift/native.dart';
import 'package:test/test.dart';
import 'package:timezone/data/latest.dart' as tzdata;
import 'package:zizhuan_core/legacy/extraction/src/ai/extract_v3_assets.dart';
import 'package:zizhuan_core/cards/src/cards.dart';
import 'package:zizhuan_core/legacy/extraction/src/corrections/corrections.dart';
import 'package:zizhuan_core/legacy/threads/src/commands/threads.dart';
import 'package:zizhuan_core/base/src/clock.dart';
import 'package:zizhuan_core/base/src/ids.dart';
import 'package:zizhuan_core/infra/src/backup/backup.dart';
import 'package:zizhuan_core/infra/src/db/database.dart';
import 'package:zizhuan_core/search/src/search.dart';
import 'package:zizhuan_core/search/src/search_index_store.dart'
    show refreshSearchIndex;
import 'package:zizhuan_core/legacy/extraction/src/pipeline/runner.dart';
import 'package:zizhuan_core/infra/src/db/store.dart';

import '../legacy/extraction/pipeline_test.dart' show FakeExtractor, fakeV3;
import 'package:zizhuan_core/assembly/assembly.dart';

Future<void> observeWrites(AppDb db) async {
  await db.customStatement(
    'CREATE TABLE index_writes(kind TEXT,owner_id TEXT)',
  );
  // FTS5 的内容影子表真实发生写入才计数，不把“处理脏项但内容没变”算重写。
  await db.customStatement(
    'CREATE TRIGGER observe_index_insert AFTER INSERT ON search_index_content '
    'BEGIN INSERT INTO index_writes VALUES (NEW.c0,NEW.c1); END',
  );
  await db.customStatement(
    'CREATE TRIGGER observe_index_delete AFTER DELETE ON search_index_content '
    'BEGIN INSERT INTO index_writes VALUES (OLD.c0,OLD.c1); END',
  );
}

void main() {
  setUpAll(tzdata.initializeTimeZones);
  late Directory temp;
  late AppDb db;
  late Store s;
  late CardCommands cards;
  late FakeExtractor fx;
  late Runner runner;
  setUp(() {
    temp = Directory.systemTemp.createTempSync('search-incremental-');
    db = assembledDb(NativeDatabase(File('${temp.path}/db')));
    s = assembledStore(
      db,
      FakeClock(DateTime.utc(2026, 11, 19, 12).millisecondsSinceEpoch),
      newId: sequentialIds('incremental'),
    );
    cards = cardCommands(s);
    fx = FakeExtractor();
    runner = Runner(s, fx, extractV3Schema);
  });
  tearDown(() async {
    await db.close();
    temp.deleteSync(recursive: true);
  });
  Future<String> publish(String text) async {
    final id = await cards.writeCard(text);
    fx.script.add((content) {
      final raw = fakeV3(content);
      ((raw['events'] as List).single as Map)['summary'] = content;
      return (error: null, raw: raw);
    });
    expect(await runner.runNext(), RunResult.done);
    return id;
  }

  Future<String> event(String card) async =>
      (await s.q('SELECT event_key FROM events WHERE card_id=?', [
            card,
          ])).single['event_key']
          as String;

  test('正常再次开库零索引重写；版本失配才全量重建', () async {
    final card = await cards.writeCard('正常启动不会重切分', autoAnalyze: false);
    await observeWrites(db);
    await db.close();
    db = assembledDb(NativeDatabase(File('${temp.path}/db')));
    s = assembledStore(db, s.clock);
    expect((await searchIndex(s, '启动')).single.id, card);
    expect(await s.q('SELECT * FROM index_writes'), isEmpty);
    await db.customStatement(
      "UPDATE settings SET value_json='\"old\"' WHERE name='search_index_version'",
    );
    await db.close();
    db = assembledDb(NativeDatabase(File('${temp.path}/db')));
    s = assembledStore(db, s.clock);
    expect((await searchIndex(s, '启动')).single.id, card);
    expect(await s.q('SELECT * FROM index_writes'), isNotEmpty);
  });

  test('写卡只插入自己的索引；摘要纠正只重写该事件和所归线，不碰其它卡线', () async {
    final a = await publish('光谱测量。'), b = await publish('测量水温。');
    final ea = await event(a),
        eb = await event(b),
        commands = ThreadCommands(s);
    final ta = await commands.createThread('课题甲'),
        tb = await commands.createThread('课题乙');
    await commands.linkThread(ea, ta);
    await commands.linkThread(eb, tb);
    await observeWrites(db);
    final c = await cards.writeCard('单独的一张新卡', autoAnalyze: false);
    expect(await s.q('SELECT DISTINCT kind,owner_id FROM index_writes'), [
      {'kind': 'card', 'owner_id': c},
    ]);
    await db.customStatement('DELETE FROM index_writes');
    await CorrectionCommands(s).overrideSummary(a, ea, '光学分析');
    expect(
      (await s.q(
        'SELECT DISTINCT kind,owner_id FROM index_writes ORDER BY kind,owner_id',
      )),
      [
        {'kind': 'event', 'owner_id': ea},
        {'kind': 'thread', 'owner_id': ta},
      ],
    );
    expect(await s.q('SELECT * FROM search_dirty'), isEmpty);
  });

  test('原始 SQL 在事务中也记脏；查询补处理外部写入，删除级联清除事件与线文档', () async {
    final card = await publish('完成实验。'),
        key = await event(card),
        thread = await ThreadCommands(s).createThread('课题');
    await ThreadCommands(s).linkThread(key, thread);
    await db.customStatement(
      "UPDATE events SET summary='原始更新' WHERE event_key=?",
      [key],
    );
    expect(
      (await s.q('SELECT kind,owner_id FROM search_dirty ORDER BY kind')),
      [
        {'kind': 'event', 'owner_id': key},
        {'kind': 'thread', 'owner_id': thread},
      ],
    );
    expect((await searchIndex(s, '原始', kinds: {'event'})).single.id, key);
    expect(await s.q('SELECT * FROM search_dirty'), isEmpty);
    await s.tx(() async {
      await db.customStatement('DELETE FROM cards WHERE id=?', [card]);
      expect(await s.q('SELECT * FROM search_dirty'), isNotEmpty);
    });
    expect(await searchIndex(s, '原始'), isEmpty);
    expect(await s.q('SELECT * FROM search_dirty'), isEmpty);
  });

  test('索引排脏只通知 search_index / search_dirty，人物页 watch 不被唤醒', () async {
    final card = await cards.writeCard('先写入记录', autoAnalyze: false);
    final emitted = <int>[];
    final first = Completer<void>();
    final sub = db
        .customSelect(
          'SELECT count(*) AS n FROM people',
          readsFrom: {db.people},
        )
        .watch()
        .listen((rows) {
          emitted.add(rows.single.data['n'] as int);
          if (!first.isCompleted) first.complete();
        });
    addTearDown(sub.cancel);
    await first.future;
    await db.customStatement("UPDATE cards SET content='改成新的摘要' WHERE id=?", [
      card,
    ]);
    await db.transaction(() => refreshSearchIndex(db));
    await pumpEventQueue();
    expect(emitted, [0]);
    expect((await searchIndex(s, '新的')).single.id, card);
  });

  test('同版本一致备份恢复零重写，保留脏队列的备份只补增量', () async {
    final card = await cards.writeCard('同版本备份', autoAnalyze: false);
    await observeWrites(db);
    await db.close();
    final backup = '${temp.path}/snapshot.zzbak',
        restore = '${temp.path}/restore.db';
    createBackup(
      dbPath: '${temp.path}/db',
      outPath: backup,
      tmpDir: temp.path,
      nowUtcMs: 1,
    );
    prepareRestore(
      backupPath: backup,
      restoreDbPath: restore,
      currentSchemaVersion: AppDb.currentSchemaVersion,
    );
    db = assembledDb(NativeDatabase(File(restore)));
    s = assembledStore(db, s.clock);
    expect((await searchIndex(s, '备份')).single.id, card);
    expect(await s.q('SELECT * FROM index_writes'), isEmpty);
    await db.customStatement("UPDATE cards SET content='待补的原始写入' WHERE id=?", [
      card,
    ]);
    await db.close();
    final next = '${temp.path}/next.db';
    createBackup(
      dbPath: restore,
      outPath: backup,
      tmpDir: temp.path,
      nowUtcMs: 2,
    );
    prepareRestore(
      backupPath: backup,
      restoreDbPath: next,
      currentSchemaVersion: AppDb.currentSchemaVersion,
    );
    db = assembledDb(NativeDatabase(File(next)));
    s = assembledStore(db, s.clock);
    expect((await searchIndex(s, '原始')).single.id, card);
    expect(await s.q('SELECT * FROM search_dirty'), isEmpty);
    expect((await s.q('SELECT DISTINCT kind,owner_id FROM index_writes')), [
      {'kind': 'card', 'owner_id': card},
    ]);
  });
}
