// 备份与恢复（docs/09 §3–§4，当前决定：未加密）。
// 文件 = 'ZZBA' ‖ 头长度(u32 LE) ‖ 头 JSON ‖ 数据库快照 ‖ SHA-256(前面全部字节)。末尾摘要覆盖头与库，任何截断或改字节都会被拒。
// 读写都分块（库里有图片后会有几百 MB，不能整份读进内存，docs/card-images-plan.md §2）；格式不变。
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:sqlite3/sqlite3.dart';

const _magic = [0x5A, 0x5A, 0x42, 0x41]; // ZZBA
const maxHeaderBytes = 4096;
const backupChunkBytes = 1 << 20;

class _DigestSink implements Sink<Digest> {
  Digest? value;
  @override
  void add(Digest data) => value = data;
  @override
  void close() {}
}

class BackupError implements Exception {
  final String code;
  BackupError(this.code);
  @override
  String toString() => 'BackupError($code)';
}

/// 测试用：在换库第 n 步之后模拟进程被杀。
class SimulatedCrash implements Exception {}

List<String> userTables(Database db) => [
      for (final r in db.select("SELECT name FROM sqlite_master WHERE type='table' AND name NOT LIKE 'sqlite_%' ORDER BY name"))
        r['name'] as String
    ];

String _quote(String path) => path.replaceAll("'", "''");
String _check(Database db, String pragma) => '${db.select('PRAGMA $pragma').first.values.first}';

/// §3.1 生成备份。调用前 App 应暂停任务 runner；dbPath 可以仍被其他连接打开（WAL 下快照只含已提交数据）。
void createBackup({required String dbPath, required String outPath, required String tmpDir, required int nowUtcMs, String appVersion = 'dev',
    int chunkBytes = backupChunkBytes}) {
  final snap = File('$tmpDir/snap.db');
  if (snap.existsSync()) snap.deleteSync();
  final db = sqlite3.open(dbPath);
  try {
    db.execute('PRAGMA wal_checkpoint(TRUNCATE)');
    db.execute("VACUUM INTO '${_quote(snap.path)}'");
  } finally {
    db.close();
  }
  int schemaVersion;
  final s = sqlite3.open(snap.path);
  try {
    s.execute('PRAGMA journal_mode=DELETE');
    schemaVersion = s.userVersion;
    final counts = {for (final t in userTables(s)) t: s.select('SELECT count(*) AS n FROM "$t"').first['n']};
    s.execute('CREATE TABLE backup_meta (key TEXT PRIMARY KEY, value TEXT NOT NULL)');
    s.execute('INSERT INTO backup_meta VALUES (?,?),(?,?),(?,?),(?,?)', [
      'format_version', '1', 'schema_version', '$schemaVersion', 'created_utc_ms', '$nowUtcMs', 'table_counts', jsonEncode(counts),
    ]);
    if (_check(s, 'integrity_check') != 'ok') throw BackupError('integrity');
  } finally {
    s.close();
  }
  final header = utf8.encode(jsonEncode({
    'format': 1, 'cipher': 'none', 'schema_version': schemaVersion, 'app_version': appVersion,
    'created_utc_ms': nowUtcMs, 'db_bytes': snap.lengthSync(),
  }));
  final prefix = Uint8List.fromList([..._magic, ...(ByteData(4)..setUint32(0, header.length, Endian.little)).buffer.asUint8List(), ...header]);
  final digest = _DigestSink(), hasher = sha256.startChunkedConversion(digest);
  final out = File(outPath).openSync(mode: FileMode.writeOnly), inp = snap.openSync();
  try {
    out.writeFromSync(prefix);
    hasher.add(prefix);
    final buf = Uint8List(chunkBytes);
    for (var n = inp.readIntoSync(buf); n > 0; n = inp.readIntoSync(buf)) {
      final part = Uint8List.sublistView(buf, 0, n);
      out.writeFromSync(part);
      hasher.add(part);
    }
    hasher.close();
    out.writeFromSync(digest.value!.bytes);
    out.flushSync();
  } finally {
    inp.closeSync();
    out.closeSync();
  }
  snap.deleteSync();
}

/// §4.1 准备：校验文件 → 写出 restore.db → 打开校验 → 去掉 backup_meta、切到 DELETE 日志模式。不碰现有数据库；失败时删掉 restore.db。
void prepareRestore({required String backupPath, required String restoreDbPath, required int currentSchemaVersion, int chunkBytes = backupChunkBytes}) {
  final restore = File(restoreDbPath);
  Never fail(String code) {
    if (restore.existsSync()) restore.deleteSync();
    throw BackupError(code);
  }

  final f = File(backupPath), length = f.lengthSync();
  if (length < 8 + 32) fail('not_backup');
  final inp = f.openSync();
  late final int hlen, dbBytes, schemaVersion;
  try {
    final head = inp.readSync(8);
    for (var i = 0; i < 4; i++) {
      if (head[i] != _magic[i]) fail('not_backup');
    }
    hlen = ByteData.sublistView(head, 4, 8).getUint32(0, Endian.little);
    if (hlen == 0 || hlen > maxHeaderBytes || 8 + hlen + 32 > length) fail('bad_header'); // 先查范围，再做任何计算
    Map<String, Object?> header;
    try {
      header = jsonDecode(utf8.decode(inp.readSync(hlen))) as Map<String, Object?>;
    } on FormatException {
      fail('bad_header');
    }
    if (header['format'] != 1 || header['cipher'] != 'none') fail('unsupported');
    final db = header['db_bytes'], schema = header['schema_version'];
    if (db is! int || schema is! int || 8 + hlen + db + 32 != length) fail('truncated');
    dbBytes = db;
    schemaVersion = schema;
    if (schemaVersion > currentSchemaVersion) fail('newer_schema');

    // 一遍读完：算前面全部字节的摘要，同时写出库快照；摘要不对就删掉写出的文件
    final digest = _DigestSink(), hasher = sha256.startChunkedConversion(digest);
    final out = restore.openSync(mode: FileMode.writeOnly);
    try {
      inp.setPositionSync(0);
      final buf = Uint8List(chunkBytes);
      var pos = 0;
      while (pos < length - 32) {
        final n = inp.readIntoSync(buf, 0, (length - 32 - pos).clamp(0, chunkBytes));
        if (n == 0) break;
        final part = Uint8List.sublistView(buf, 0, n);
        hasher.add(part);
        final a = (8 + hlen - pos).clamp(0, n), b = (8 + hlen + dbBytes - pos).clamp(0, n); // 这一块里属于库快照的部分
        if (b > a) out.writeFromSync(part, a, b);
        pos += n;
      }
      out.flushSync();
    } finally {
      out.closeSync();
    }
    hasher.close();
    final want = inp.readSync(32);
    for (var i = 0; i < 32; i++) {
      if (digest.value!.bytes[i] != want[i]) fail('checksum');
    }
  } finally {
    inp.closeSync();
  }

  final db = sqlite3.open(restoreDbPath);
  String? problem;
  try {
    if (_check(db, 'integrity_check') != 'ok') {
      problem = 'integrity';
    } else if (db.select('PRAGMA foreign_key_check').isNotEmpty) {
      problem = 'foreign_key';
    } else if (db.userVersion != schemaVersion) {
      problem = 'meta';
    } else {
      final meta = {for (final r in db.select('SELECT key, value FROM backup_meta')) r['key'] as String: r['value'] as String};
      final counts = jsonDecode(meta['table_counts']!) as Map<String, Object?>;
      for (final e in counts.entries) {
        if (db.select('SELECT count(*) AS n FROM "${e.key}"').first['n'] != e.value) problem = 'counts';
      }
      if (problem == null) {
        // 此处只准备副本；恢复后由 AppDb 打开连接时沿 Drift 的版本步骤升级（支持 v1/v2 → 当前版本）。
        db.execute('DROP TABLE backup_meta');
        db.execute('PRAGMA journal_mode=DELETE');
      }
    }
  } on SqliteException {
    problem = 'unreadable';
  } finally {
    db.close();
  }
  if (problem != null) fail(problem);
}

String _marker(String dir) => '$dir/restore.json';

/// §4.2 换库。调用前 App 必须已暂停 runner、关闭所有连接（包括 Drift）。
void swapIn({required String dir, required int ts, int? crashAfterStep}) {
  final db = '$dir/db';
  final c = sqlite3.open(db);
  try {
    c.execute('PRAGMA wal_checkpoint(TRUNCATE)');
    c.execute('PRAGMA journal_mode=DELETE');
  } finally {
    c.close();
  }
  if (File('$db-wal').existsSync() || File('$db-shm').existsSync()) throw BackupError('wal_present');
  final tmp = File('${_marker(dir)}.tmp')..writeAsStringSync(jsonEncode({'ts': ts}), flush: true);
  tmp.renameSync(_marker(dir)); // 步骤 1：写标记
  if (crashAfterStep == 1) throw SimulatedCrash();
  File(db).renameSync('$dir/db.old-$ts'); // 步骤 2
  if (crashAfterStep == 2) throw SimulatedCrash();
  File('$dir/restore.db').renameSync(db); // 步骤 3
  if (crashAfterStep == 3) throw SimulatedCrash();
  if (!_finish(dir)) {
    _rollback(dir, ts);
    throw BackupError('self_check');
  }
}

/// 重置所有数据（设置页）：当前库改名留作 `db.old-<ts>`（和恢复一样，下次备份成功后删除），之后启动时新建一个空库。
/// 调用方已关掉所有连接。不写标记：中途被杀时，下次启动 db 不在就新建空库，旧库照样留着。WAL 合并不了就不动、抛错。
void resetData({required String dir, required int ts}) {
  final db = '$dir/db';
  if (!File(db).existsSync()) return;
  final c = sqlite3.open(db);
  try {
    c.execute('PRAGMA wal_checkpoint(TRUNCATE)');
    c.execute('PRAGMA journal_mode=DELETE');
  } finally {
    c.close();
  }
  if (File('$db-wal').existsSync() || File('$db-shm').existsSync()) throw BackupError('wal_present');
  File(db).renameSync('$dir/db.old-$ts');
}

/// 步骤 4：WAL、自检、运行中的任务退回排队，删除标记。返回 false 表示自检失败（标记保留，由调用方回滚）。
bool _finish(String dir) {
  try {
    final c = sqlite3.open('$dir/db');
    try {
      c.execute('PRAGMA journal_mode=WAL');
      if (_check(c, 'integrity_check') != 'ok') return false;
      c.execute("UPDATE processing_jobs SET state='queued', lease_token=NULL, lease_until_utc_ms=NULL WHERE state='running'");
    } finally {
      c.close();
    }
  } on SqliteException {
    return false;
  }
  File(_marker(dir)).deleteSync();
  return true;
}

void _deleteDb(String path) {
  for (final p in [path, '$path-wal', '$path-shm', '$path-journal']) {
    if (File(p).existsSync()) File(p).deleteSync();
  }
}

void _rollback(String dir, int ts) {
  _deleteDb('$dir/db');
  File('$dir/db.old-$ts').renameSync('$dir/db');
  _reopenWal('$dir/db');
  File(_marker(dir)).deleteSync();
}

void _reopenWal(String path) {
  final c = sqlite3.open(path);
  try {
    c.execute('PRAGMA journal_mode=WAL');
  } finally {
    c.close();
  }
}

enum RepairOutcome { nothingToDo, abortedBeforeSwap, completed, rolledBack, needsUserChoice }

/// §4.3 启动修复：只按文件现场判断。打开数据库之前调用。
RepairOutcome repairOnStartup(String dir) {
  final tmp = File('${_marker(dir)}.tmp');
  if (tmp.existsSync()) tmp.deleteSync(); // 标记没写完就被杀：等同没有开始
  final marker = File(_marker(dir));
  if (!marker.existsSync()) return RepairOutcome.nothingToDo;
  final ts = (jsonDecode(marker.readAsStringSync()) as Map)['ts'] as int;
  final old = File('$dir/db.old-$ts').existsSync();
  final db = File('$dir/db').existsSync();
  final restore = File('$dir/restore.db');
  final r = restore.existsSync();
  if (!old && db) {
    if (r) restore.deleteSync();
    marker.deleteSync();
    _reopenWal('$dir/db');
    return RepairOutcome.abortedBeforeSwap;
  }
  if (old && !db && r) {
    restore.renameSync('$dir/db');
  } else if (old && !db && !r) {
    File('$dir/db.old-$ts').renameSync('$dir/db');
    _reopenWal('$dir/db');
    marker.deleteSync();
    return RepairOutcome.rolledBack;
  } else if (!(old && db && !r)) {
    return RepairOutcome.needsUserChoice; // 三个文件都在，或新旧库都不在：不动任何文件
  }
  if (_finish(dir)) return RepairOutcome.completed;
  _rollback(dir, ts);
  return RepairOutcome.rolledBack;
}
