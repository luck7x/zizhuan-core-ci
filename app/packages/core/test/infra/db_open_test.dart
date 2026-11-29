// 开库协调（architecture §2.5 第 5 条）：开库步骤按装配顺序、在第一次读取之前执行；外键已打开；带上"这次是否刚迁移"。
import 'package:drift/drift.dart' show Variable;
import 'package:drift/native.dart';
import 'package:test/test.dart';
import 'package:zizhuan_core/assembly/assembly.dart';
import 'package:zizhuan_core/infra/src/db/database.dart';
import 'package:zizhuan_core/search/src/search_index_store.dart';

void main() {
  test('开库步骤按顺序、在第一次读取之前执行，外键已打开', () async {
    final log = <String>[];
    final db = AppDb(NativeDatabase.memory(), onOpen: [
      (d, {required hadUpgrade}) async {
        final fk = (await d.customSelect('PRAGMA foreign_keys').getSingle()).data.values.single;
        log.add('a fk=$fk upgrade=$hadUpgrade');
      },
      (d, {required hadUpgrade}) async => log.add('b'),
    ]);
    addTearDown(db.close);
    expect(log, isEmpty); // 懒打开：第一次读取时才开库
    await db.customSelect('SELECT 1').get();
    expect(log, ['a fk=1 upgrade=false', 'b']);
    await db.customSelect('SELECT 1').get();
    expect(log, hasLength(2)); // 只在开库时执行一次
  });

  test('装配好的库开库时准备搜索索引：写入索引版本', () async {
    final db = assembledDb(NativeDatabase.memory());
    addTearDown(db.close);
    final rows = await db.customSelect('SELECT value_json FROM settings WHERE name=?', variables: [Variable(searchIndexVersionSetting)]).get();
    expect(rows.single.data['value_json'], '"$searchIndexVersion"');
  });
}
