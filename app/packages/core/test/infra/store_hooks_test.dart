// Store 提交前钩子（architecture §2.5 第 4 条）：只在最外层事务提交前、按顺序执行；嵌套事务不触发；钩子抛错整笔回滚。
import 'package:drift/native.dart';
import 'package:test/test.dart';
import 'package:zizhuan_core/base/src/clock.dart';
import 'package:zizhuan_core/base/src/ids.dart';
import 'package:zizhuan_core/infra/src/db/database.dart';
import 'package:zizhuan_core/infra/src/db/store.dart';
import 'package:zizhuan_core/assembly/assembly.dart';

void main() {
  late AppDb db;
  late List<String> log;
  setUp(() {
    db = assembledDb(NativeDatabase.memory());
    log = [];
  });
  tearDown(() => db.close());

  Store store({bool fail = false}) => Store(db, FakeClock(0), newId: sequentialIds('h'), beforeCommit: [
        (d) async {
          final n = (await d.customSelect("SELECT COUNT(*) AS n FROM settings WHERE name LIKE 'hook:%'").getSingle()).data['n'];
          log.add('a$n');
        },
        (d) async {
          log.add('b');
          if (fail) throw StateError('钩子失败');
        },
      ]);

  Future<void> put(Store s, String name) =>
      s.x("INSERT INTO settings(name,value_json) VALUES (?, '1')", ['hook:$name']);

  test('最外层提交前按顺序执行一次，看得到本事务的全部写入；嵌套事务不触发', () async {
    final s = store();
    await s.tx(() async {
      await put(s, '1');
      await s.tx(() => put(s, '2'));
      await s.tx(() => put(s, '3'));
      expect(log, isEmpty);
    });
    expect(log, ['a3', 'b']);
  });

  test('事务外的单条写入也包成事务、触发钩子', () async {
    final s = store();
    await put(s, 'x');
    expect(log, ['a1', 'b']);
  });

  test('钩子抛错：整笔回滚，源数据不留下', () async {
    final s = store(fail: true);
    await expectLater(s.tx(() async {
      await put(s, '1');
      await s.tx(() => put(s, '2'));
    }), throwsStateError);
    expect(await db.customSelect("SELECT 1 FROM settings WHERE name LIKE 'hook:%'").get(), isEmpty);
  });

  test('嵌套事务失败被外层接住：嵌套的写入回滚，钩子照常在外层提交前执行', () async {
    final s = store();
    await s.tx(() async {
      await put(s, '1');
      try {
        await s.tx(() async {
          await put(s, '2');
          throw StateError('内层失败');
        });
      } on StateError {
        // 外层继续
      }
    });
    expect(log, ['a1', 'b']);
  });
}
