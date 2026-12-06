import 'dart:async';
import 'dart:io';

import 'package:drift/native.dart';
import 'package:test/test.dart';
import 'package:timezone/data/latest.dart' as tzdata;
import 'package:zizhuan_core/cards/src/cards.dart';
import 'package:zizhuan_core/base/src/clock.dart';
import 'package:zizhuan_core/base/src/ids.dart';
import 'package:zizhuan_core/infra/src/backup/backup.dart';
import 'package:zizhuan_core/infra/src/db/database.dart';
import 'package:zizhuan_core/search/src/search.dart';
import 'package:zizhuan_core/search/src/search_index_store.dart'
    show refreshSearchIndex;
import 'package:zizhuan_core/infra/src/db/store.dart';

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
  setUp(() {
    temp = Directory.systemTemp.createTempSync('search-incremental-');
    db = assembledDb(NativeDatabase(File('${temp.path}/db')));
    s = assembledStore(
      db,
      FakeClock(DateTime.utc(2026, 11, 19, 12).millisecondsSinceEpoch),
      newId: sequentialIds('incremental'),
    );
    cards = cardCommands(s);
  });
  tearDown(() async {
    await db.close();
    temp.deleteSync(recursive: true);
  });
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

  test('写卡只插入自己的索引；改正文只重写那张卡，改人名只重写那个人', () async {
    final a = await cards.writeCard('光谱测量。');
    await cards.writeCard('测量水温。');
    for (final id in ['p', 'q']) {
      await s.x("INSERT INTO people(id,display_name,palette_id,confirmed_utc_ms) VALUES (?,?,0,1)", [id, '人物$id']);
    }
    await observeWrites(db);
    Future<List<Row>> written() async {
      final rows = await s.q('SELECT DISTINCT kind,owner_id FROM index_writes ORDER BY kind,owner_id');
      await db.customStatement('DELETE FROM index_writes');
      return rows;
    }

    final c = await cards.writeCard('单独的一张新卡', autoAnalyze: false);
    expect(await written(), [{'kind': 'card', 'owner_id': c}]);
    await cards.editCard(a, '光学分析。', expectedRevision: 1);
    expect(await written(), [{'kind': 'card', 'owner_id': a}]);
    await peopleCommands(s).editPerson('p', name: '新名字');
    expect(await written(), [{'kind': 'person', 'owner_id': 'p'}]);
    expect(await s.q('SELECT * FROM search_dirty'), isEmpty);
  });

  test('原始 SQL 在事务中也记脏；查询补处理外部写入，删除清掉文档', () async {
    final card = await cards.writeCard('完成实验。');
    await db.customStatement("UPDATE cards SET content='原始更新' WHERE id=?", [card]);
    expect(await s.q('SELECT kind,owner_id FROM search_dirty'), [{'kind': 'card', 'owner_id': card}]);
    expect((await searchIndex(s, '原始', kinds: {'card'})).single.id, card);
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
