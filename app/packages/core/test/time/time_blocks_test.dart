// 时间块与分类命令（docs/time-blocks-plan §2.3）：校验、撤销凭据与守卫、删除分类、清理。
import 'package:drift/native.dart';
import 'package:test/test.dart';
import 'package:zizhuan_core/time/src/commands/time_blocks.dart';
import 'package:zizhuan_core/base/src/clock.dart';
import 'package:zizhuan_core/base/src/ids.dart';
import 'package:zizhuan_core/infra/src/db/database.dart';
import 'package:zizhuan_core/infra/src/db/store.dart';
import 'package:zizhuan_core/infra/src/commands/command_log.dart';
import 'package:zizhuan_core/assembly/assembly.dart';

void main() {
  late AppDb db;
  late Store s;
  late FakeClock clock;
  late TimeCommands t;
  int at(int h, [int m = 0]) => DateTime.utc(2026, 11, 25, h, m).millisecondsSinceEpoch;
  Matcher rejected(String reason) => throwsA(isA<CommandRejected>().having((e) => e.reason, 'reason', reason));
  Future<Map<String, Object?>> block(String id) async => (await s.q('SELECT * FROM time_blocks WHERE id=?', [id])).single;
  Future<Map<String, Object?>> cat(String id) async => (await s.q('SELECT * FROM time_categories WHERE id=?', [id])).single;

  setUp(() {
    db = assembledDb(NativeDatabase.memory());
    clock = FakeClock(at(12));
    s = assembledStore(db, clock, newId: sequentialIds('t'));
    t = TimeCommands(s);
  });
  tearDown(() => db.close());

  test('新建：去首尾空白、5 分钟对齐、5 分钟到 24 小时、标题按字素计 40、分类必须有效', () async {
    final (id, _) = await t.createBlock(title: '  写代码 ', categoryId: 'tc-work', startUtcMs: at(1), endUtcMs: at(2, 30), tz: 'Asia/Shanghai');
    expect([(await block(id))['title'], (await block(id))['category_id'], (await block(id))['revision']], ['写代码', 'tc-work', 1]);
    Future<void> make({int? start, int? end, String title = '', String? cat}) =>
        t.createBlock(title: title, categoryId: cat, startUtcMs: start ?? at(1), endUtcMs: end ?? at(2), tz: 'Asia/Shanghai');
    expect(make(start: at(1, 3)), rejected('not_aligned'));
    expect(make(end: at(1)), rejected('end_before_start'));
    expect(make(end: at(1) + 86400000 + 300000), rejected('too_long'));
    expect(make(title: '👨‍👩‍👧' * 41), rejected('title_too_long'));
    await make(title: '👨‍👩‍👧' * 40); // 每个家庭表情是一个字素
    await make(end: at(1) + 86400000); // 正好 24 小时
    expect(make(cat: 'nope'), rejected('category_missing'));
  });

  test('修改：没变返回 null；撤销写回旧值；之后又改过就撤销不了；凭据只能用一次', () async {
    final (id, _) = await t.createBlock(title: '开会', startUtcMs: at(1), endUtcMs: at(2), tz: 'Asia/Shanghai');
    expect(await t.updateBlock(id, title: '开会', startUtcMs: at(1), endUtcMs: at(2), bigEventId: null), isNull);
    final u = (await t.updateBlock(id, title: '开会', categoryId: 'tc-work', startUtcMs: at(1), endUtcMs: at(3), bigEventId: null))!;
    await t.undo(u);
    final b = await block(id);
    expect([b['category_id'], b['end_utc_ms'], b['revision']], [null, at(2), 3]);
    expect(t.undo(u), rejected('already_undone'));
    final u2 = (await t.updateBlock(id, title: '周会', startUtcMs: at(1), endUtcMs: at(2), bigEventId: null))!;
    await t.updateBlock(id, title: '周会改', startUtcMs: at(1), endUtcMs: at(2), bigEventId: null);
    expect(t.undo(u2), rejected('later_changes'));
    expect((await block(id))['title'], '周会改');
  });

  test('新建与删除的撤销；删除后原分类没了，恢复成未分类', () async {
    final (id, created) = await t.createBlock(title: 'a', startUtcMs: at(1), endUtcMs: at(2), tz: 'Asia/Shanghai');
    await t.undo(created);
    expect((await block(id))['deleted_utc_ms'], isNotNull);
    final (id2, _) = await t.createBlock(title: 'b', categoryId: 'tc-fun', startUtcMs: at(1), endUtcMs: at(2), tz: 'Asia/Shanghai');
    final del = await t.deleteBlock(id2);
    expect(t.deleteBlock(id2), rejected('deleted'));
    await t.deleteCategory('tc-fun');
    await t.undo(del);
    expect([(await block(id2))['deleted_utc_ms'], (await block(id2))['category_id']], [null, null]);
  });

  test('分类：重名、空名、超长、颜色不透明；改名改色；上移下移及撤销', () async {
    expect(t.createCategory('工作', 0xFF112233), rejected('name_taken'));
    expect(t.createCategory('  ', 0xFF112233), rejected('name_empty'));
    expect(t.createCategory('一二三四五六七八九十一二三', 0xFF112233), rejected('name_too_long'));
    expect(t.createCategory('阅读', 0x80112233), rejected('color_invalid'));
    final (id, _) = await t.createCategory(' 阅读 ', 0xFF112233);
    expect([(await cat(id))['name'], (await cat(id))['sort_order']], ['阅读', 9]); // 排在 9 个预设之后
    expect(t.updateCategory(id, name: '学习'), rejected('name_taken'));
    final u = (await t.updateCategory(id, name: '看书', argb: 0xFF445566))!;
    await t.undo(u);
    expect([(await cat(id))['name'], (await cat(id))['color_argb']], ['阅读', 0xFF112233]);
    Future<List<String>> order() async => [for (final r in await s.q('SELECT id FROM time_categories WHERE deleted_utc_ms IS NULL ORDER BY sort_order')) r['id'] as String];
    expect(await t.moveCategory('tc-work', -1), isNull);
    final mv = (await t.moveCategory('tc-work', 1))!;
    expect((await order()).take(2), ['tc-study', 'tc-work']);
    await t.undo(mv);
    expect((await order()).take(2), ['tc-work', 'tc-study']);
  });

  test('删除分类：块变未分类；撤销时只恢复之后没再改过的块', () async {
    final (a, _) = await t.createBlock(title: 'a', categoryId: 'tc-work', startUtcMs: at(1), endUtcMs: at(2), tz: 'Asia/Shanghai');
    final (b, _) = await t.createBlock(title: 'b', categoryId: 'tc-work', startUtcMs: at(3), endUtcMs: at(4), tz: 'Asia/Shanghai');
    expect(await t.blocksUsing('tc-work'), 2);
    final u = await t.deleteCategory('tc-work');
    expect([(await block(a))['category_id'], (await block(b))['category_id'], await t.blocksUsing('tc-work')], [null, null, 0]);
    await t.updateBlock(b, title: 'b', categoryId: 'tc-study', startUtcMs: at(3), endUtcMs: at(4), bigEventId: null);
    await t.undo(u);
    expect([(await cat('tc-work'))['deleted_utc_ms'], (await block(a))['category_id'], (await block(b))['category_id']], [null, 'tc-work', 'tc-study']);
  });

  test('删除分类后又建了同名分类：撤销不了', () async {
    final u = await t.deleteCategory('tc-work');
    await t.createCategory('工作', 0xFF000000);
    expect(t.undo(u), rejected('later_changes'));
  });

  test('清理：软删满 30 天的块与分类彻底删除；分类删掉后软删块的引用置空', () async {
    final (keep, _) = await t.createBlock(title: 'keep', categoryId: 'tc-rest', startUtcMs: at(1), endUtcMs: at(2), tz: 'Asia/Shanghai');
    final (gone, _) = await t.createBlock(title: 'gone', startUtcMs: at(1), endUtcMs: at(2), tz: 'Asia/Shanghai');
    final (soft, _) = await t.createBlock(title: 'soft', categoryId: 'tc-fun', startUtcMs: at(1), endUtcMs: at(2), tz: 'Asia/Shanghai');
    await t.deleteBlock(gone);
    clock.advance(const Duration(days: 20));
    await t.deleteBlock(soft);
    await t.deleteCategory('tc-fun');
    clock.advance(const Duration(days: 11));
    expect(await t.purgeExpired(), 1);
    expect(await s.q('SELECT id FROM time_blocks WHERE id=?', [gone]), isEmpty);
    clock.advance(const Duration(days: 20));
    expect(await t.purgeExpired(), 2); // soft 与 tc-fun
    expect([(await block(keep))['category_id'], (await s.q("SELECT 1 FROM time_categories WHERE id='tc-fun'")).length], ['tc-rest', 0]);
  });
}
