// sqlite3 3.9.1 默认 hook：src/hook/compile/description.dart → GitHub release sqlite3-3.9.1。
// Android arm64 预编译库 SHA-256（与包内 asset_hashes.dart 一致）：
// e684ef8646ffd48b95bae58bf29c55ffd85acebac2a7118ffde9fd02df37d629，含 ENABLE_FTS5。
// Android x64：ff28e78c5b790b3eafc15ceface32c3f5626ef80f622a726c60b0b802825699a，含 ENABLE_FTS5。
// Windows x64：643956b011d5c705c6eae79d93085f5b206e4bfecf5d57a05aea3e2242612028。
// https://github.com/simolus3/sqlite3.dart/releases/tag/sqlite3-3.9.1
import 'package:drift/drift.dart';
import 'package:drift/native.dart';
import 'package:test/test.dart';
import 'package:zizhuan_core/assembly/assembly.dart';

void main() {
  test('实际 Drift 连接具备 ENABLE_FTS5、MATCH 与 bm25', () async {
    final db = assembledDb(NativeDatabase.memory());
    addTearDown(db.close);
    final options = (await db.customSelect('PRAGMA compile_options').get())
        .map((r) => r.data.values.single)
        .toList();
    expect(options, contains('ENABLE_FTS5'));
    await db.customStatement(
      "CREATE VIRTUAL TABLE fts_probe USING fts5(body, tokenize='unicode61')",
    );
    await db.customStatement("INSERT INTO fts_probe VALUES ('找实 实习')");
    final rows = await db
        .customSelect(
          "SELECT body, bm25(fts_probe) AS score FROM fts_probe WHERE fts_probe MATCH ?",
          variables: [Variable<String>('"实习"')],
        )
        .get();
    expect(rows.single.data['body'], '找实 实习');
    expect(rows.single.data['score'], isA<double>());
    print('[FTS5] ENABLE_FTS5; MATCH=实习; bm25=${rows.single.data['score']}');
  });
}
