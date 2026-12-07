import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:drift/native.dart';
import 'package:sqlite3/sqlite3.dart';
import 'package:test/test.dart';
import 'package:zizhuan_core/infra/src/backup/backup.dart';
import 'package:zizhuan_core/infra/src/db/database.dart';

import '../support/sample.dart';
import 'package:zizhuan_core/assembly/assembly.dart';

late Directory tmp;

/// 模拟 App：Drift 建库（WAL），可选写入合成数据与一个标记 who。
Future<String> makeApp(String name, {bool sample = true, String? who}) async {
  final dir = Directory('${tmp.path}/$name')..createSync();
  final path = '${dir.path}/db';
  final d = assembledDb(NativeDatabase(File(path), setup: (db) => db.execute('PRAGMA journal_mode=WAL')));
  await d.customSelect('SELECT 1').get();
  await d.close();
  final r = sqlite3.open(path);
  r.execute('PRAGMA foreign_keys=ON');
  if (sample) r.execute(sampleSql);
  if (who != null) r.execute("INSERT INTO settings VALUES ('who', ?)", [who]);
  r.close();
  return dir.path;
}

Map<String, String> dump(String path) {
  final db = sqlite3.open(path);
  try {
    return {for (final t in userTables(db)) t: jsonEncode(db.select('SELECT * FROM "$t"').map(jsonEncode).toList()..sort())};
  } finally {
    db.close();
  }
}

String? who(String dir) {
  final db = sqlite3.open('$dir/db');
  try {
    final r = db.select("SELECT value_json FROM settings WHERE name='who'");
    return r.isEmpty ? null : r.first['value_json'] as String;
  } finally {
    db.close();
  }
}

String backupOf(String dir) {
  final out = '${tmp.path}/${dir.split(RegExp(r'[\\/]')).last}.zzbak';
  createBackup(dbPath: '$dir/db', outPath: out, tmpDir: dir, nowUtcMs: 1763200000000);
  return out;
}

void main() {
  setUp(() => tmp = Directory.systemTemp.createTempSync('zz-backup-'));
  tearDown(() => tmp.deleteSync(recursive: true));

  test('分块读写（块比库小得多）：带图片的库生成、恢复后逐表一致', () async {
    final a = await makeApp('a');
    final r = sqlite3.open('$a/db');
    r.execute("INSERT INTO images (sha256, bytes, thumb, width, height, created_utc_ms) VALUES ('s1', randomblob(300000), randomblob(2000), 1600, 1200, 1)");
    r.close();
    final out = '${tmp.path}/a.zzbak';
    createBackup(dbPath: '$a/db', outPath: out, tmpDir: a, nowUtcMs: 1763200000000, chunkBytes: 777);
    final b = await makeApp('b', sample: false);
    prepareRestore(backupPath: out, restoreDbPath: '$b/restore.db', currentSchemaVersion: AppDb.currentSchemaVersion, chunkBytes: 513);
    swapIn(dir: b, ts: 100);
    final before = dump('$a/db'), after = dump('$b/db');
    for (final t in before.keys.where((t) => t != 'processing_jobs')) {
      expect(after[t], before[t], reason: t);
    }
    final bytes = File(out).readAsBytesSync();
    bytes[bytes.length ~/ 2] ^= 1; // 改中间一个字节：分块校验照样拒绝
    File(out).writeAsBytesSync(bytes);
    expect(() => prepareRestore(backupPath: out, restoreDbPath: '$b/restore2.db', currentSchemaVersion: AppDb.currentSchemaVersion, chunkBytes: 513),
        throwsA(isA<BackupError>().having((e) => e.code, 'code', 'checksum')));
    expect(File('$b/restore2.db').existsSync(), isFalse);
  });

  test('重置所有数据：旧库改名留着（数据都在），db 不在；启动不当成换库中断；之后新建的是空库', () async {
    final a = await makeApp('a', who: 'x');
    final before = dump('$a/db');
    resetData(dir: a, ts: 5);
    expect(File('$a/db').existsSync(), isFalse);
    expect(dump('$a/db.old-5'), before);
    expect(repairOnStartup(a), RepairOutcome.nothingToDo);
    final fresh = assembledDb(NativeDatabase(File('$a/db')));
    expect((await fresh.customSelect('SELECT count(*) AS n FROM cards').getSingle()).data['n'], 0);
    expect((await fresh.customSelect('SELECT count(*) AS n FROM settings WHERE name=\'who\'').getSingle()).data['n'], 0);
    await fresh.close();
  });

  test('生成 → 新装 App 恢复 → 逐表一致；运行中的任务退回排队', () async {
    final a = await makeApp('a');
    final file = backupOf(a);
    final b = await makeApp('b', sample: false); // 卸载重装后的空库
    prepareRestore(backupPath: file, restoreDbPath: '$b/restore.db', currentSchemaVersion: AppDb.currentSchemaVersion);
    swapIn(dir: b, ts: 100);
    expect(repairOnStartup(b), RepairOutcome.nothingToDo);
    final before = dump('$a/db'), after = dump('$b/db');
    expect(after.keys, isNot(contains('backup_meta')));
    expect(after.keys.toSet(), before.keys.toSet());
    for (final t in before.keys.where((t) => t != 'processing_jobs')) {
      expect(after[t], before[t], reason: t);
    }
    final job = sqlite3.open('$b/db');
    expect(job.select("SELECT state, lease_token FROM processing_jobs WHERE id='j1'").first.values, ['queued', null]);
    expect(job.select('PRAGMA journal_mode').first.values.first, 'wal');
    job.close();
    expect(File('$b/db.old-100').existsSync(), isTrue);
  });

  group('损坏或不合规的备份被拒，且不留下 restore.db', () {
    late String a, b, file;
    late Uint8List good;
    setUp(() async {
      a = await makeApp('a');
      b = await makeApp('b', sample: false);
      file = backupOf(a);
      good = File(file).readAsBytesSync();
    });
    void expectRejected(Uint8List bytes, String code) {
      final f = File('${tmp.path}/bad.zzbak')..writeAsBytesSync(bytes);
      expect(() => prepareRestore(backupPath: f.path, restoreDbPath: '$b/restore.db', currentSchemaVersion: AppDb.currentSchemaVersion),
          throwsA(isA<BackupError>().having((e) => e.code, 'code', code)));
      expect(File('$b/restore.db').existsSync(), isFalse);
    }

    test('截断末尾 1 字节', () => expectRejected(Uint8List.sublistView(good, 0, good.length - 1), 'truncated'));
    test('截断一半', () => expectRejected(Uint8List.sublistView(good, 0, good.length ~/ 2), 'truncated'));
    test('改数据库中间 1 字节', () => expectRejected(Uint8List.fromList(good)..[good.length ~/ 2] ^= 0x01, 'checksum'));
    test('改头里的 app_version', () {
      final s = latin1.decode(good.sublist(0, 200));
      final i = s.indexOf('"dev"') + 2;
      expectRejected(Uint8List.fromList(good)..[i] ^= 0x20, 'checksum');
    });
    test('头长度超过 4 KiB（不做任何计算就拒绝）', () {
      final bad = Uint8List.fromList(good);
      ByteData.sublistView(bad, 4, 8).setUint32(0, 1 << 30, Endian.little);
      expectRejected(bad, 'bad_header');
    });
    test('不是备份文件', () => expectRejected(Uint8List.fromList(List.filled(1000, 7)), 'not_backup'));
    test('schema 版本高于当前 App', () async {
      final r = sqlite3.open('$a/db');
      r.userVersion = AppDb.currentSchemaVersion + 1;
      r.close();
      expectRejected(File(backupOf(a)).readAsBytesSync(), 'newer_schema');
    });
  });

  group('换库每一步之后被杀，启动修复结果正确（09 §4.3）', () {
    late String b;
    setUp(() async {
      final a = await makeApp('a', who: 'new');
      b = await makeApp('b', sample: false, who: 'old');
      prepareRestore(backupPath: backupOf(a), restoreDbPath: '$b/restore.db', currentSchemaVersion: AppDb.currentSchemaVersion);
    });
    void crashAt(int step) => expect(() => swapIn(dir: b, ts: 7, crashAfterStep: step), throwsA(isA<SimulatedCrash>()));

    test('第 1 步后（只写了标记）→ 放弃恢复，旧库照常', () {
      crashAt(1);
      expect(repairOnStartup(b), RepairOutcome.abortedBeforeSwap);
      expect(who(b), 'old');
      expect(File('$b/restore.db').existsSync(), isFalse);
      expect(repairOnStartup(b), RepairOutcome.nothingToDo);
    });
    test('第 2 步后（旧库已改名）→ 补做第 3、4 步', () {
      crashAt(2);
      expect(repairOnStartup(b), RepairOutcome.completed);
      expect(who(b), 'new');
      expect(repairOnStartup(b), RepairOutcome.nothingToDo);
    });
    test('第 3 步后（新库已就位）→ 补做第 4 步', () {
      crashAt(3);
      expect(repairOnStartup(b), RepairOutcome.completed);
      expect(who(b), 'new');
    });
    test('新库丢失（旧库在、db 与 restore.db 都不在）→ 回滚', () {
      crashAt(2);
      File('$b/restore.db').deleteSync();
      expect(repairOnStartup(b), RepairOutcome.rolledBack);
      expect(who(b), 'old');
    });
    test('第 4 步自检失败 → 删除新库、回滚', () {
      crashAt(3);
      File('$b/db').writeAsBytesSync(List.filled(8192, 0x42));
      expect(repairOnStartup(b), RepairOutcome.rolledBack);
      expect(who(b), 'old');
      expect(File('$b/restore.json').existsSync(), isFalse);
    });
    test('三个文件都在 → 不动任何文件，交给用户选择', () {
      crashAt(3);
      File('$b/db').copySync('$b/restore.db');
      expect(repairOnStartup(b), RepairOutcome.needsUserChoice);
      for (final f in ['db', 'restore.db', 'db.old-7', 'restore.json']) {
        expect(File('$b/$f').existsSync(), isTrue, reason: f);
      }
    });
    test('标记临时文件残留 → 视为没有开始', () {
      File('$b/restore.json.tmp').writeAsStringSync('{"ts":7}');
      expect(repairOnStartup(b), RepairOutcome.nothingToDo);
      expect(File('$b/restore.json.tmp').existsSync(), isFalse);
    });
  });
}
