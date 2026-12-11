// 计时（commands/timer.dart）：开始 / 结束取整、每次的"最长"与不跨天、休息可跨天、分类预设的最长、到点自动结束、放弃与接着计；
// 跨日界线的休息挪动时间页的一天（domain/day_window.dart）。
import 'package:drift/native.dart';
import 'package:test/test.dart';
import 'package:zizhuan_core/assembly/assembly.dart';
import 'package:zizhuan_core/base/src/clock.dart';
import 'package:zizhuan_core/base/src/ids.dart';
import 'package:zizhuan_core/base/src/tz.dart';
import 'package:zizhuan_core/infra/src/commands/command_log.dart';
import 'package:zizhuan_core/infra/src/db/database.dart';
import 'package:zizhuan_core/infra/src/db/store.dart';
import 'package:zizhuan_core/time/src/commands/time_blocks.dart';
import 'package:zizhuan_core/time/src/commands/timer.dart';
import 'package:zizhuan_core/time/src/domain/day_window.dart';

void main() {
  late AppDb db;
  late Store s;
  late FakeClock clock;
  late TimeCommands blocks;
  late TimerCommands t;
  int sh(int d, int h, [int m = 0]) => DateTime.utc(2026, 12, d, h - 8, m).millisecondsSinceEpoch; // 上海 12 月 d 日 h:m
  Matcher rejected(String reason) => throwsA(isA<CommandRejected>().having((e) => e.reason, 'reason', reason));
  Future<List<(int, int, String?)>> saved() async =>
      [for (final r in await s.q('SELECT * FROM time_blocks ORDER BY start_utc_ms')) (r['start_utc_ms'] as int, r['end_utc_ms'] as int, r['category_id'] as String?)];

  setUpAll(initTimeZones);
  setUp(() {
    db = assembledDb(NativeDatabase.memory());
    clock = FakeClock(sh(10, 14, 3));
    s = assembledStore(db, clock, newId: sequentialIds('t'));
    blocks = TimeCommands(s);
    t = TimerCommands(s, blocks, boundaryMin: 240, tz: 'Asia/Shanghai');
  });
  tearDown(() => db.close());

  test('上限：开始 + 最长；不是休息的不过这一天的日界线（4:00）；休息可以跨天', () {
    int cap(int start, {int max = 180, bool rest = false}) => timerCapMs(start, maxMin: max, rest: rest, boundaryMin: 240, tz: 'Asia/Shanghai');
    expect(cap(sh(10, 14)), sh(10, 17));
    expect(cap(sh(10, 14), max: 90), sh(10, 15, 30));
    expect(cap(sh(11, 2, 30)), sh(11, 4)); // 凌晨 2:30 还算 10 日，到 4:00 为止
    expect(cap(sh(10, 23), max: 720, rest: true), sh(11, 11));
    expect([isRestCategory('rest', '歇会'), isRestCategory(null, '午睡'), isRestCategory('fun', '娱乐')], [true, true, false]);
  });

  test('开始按 5 分钟向下取整，结束按最近的 5 分钟、至少 5 分钟', () async {
    await t.start(RunningTimer(startUtcMs: sh(10, 14, 3), title: ' 写报告 ', categoryId: 'tc-work'));
    expect((await t.running())!.startUtcMs, sh(10, 14));
    clock.ms = sh(10, 14, 43);
    final r = (await t.stop())!;
    expect(r.endUtcMs, sh(10, 14, 45));
    expect(await saved(), [(sh(10, 14), sh(10, 14, 45), 'tc-work')]);
    expect((await s.q('SELECT title FROM time_blocks')).single['title'], '写报告');
    expect(await t.running(), isNull);
    await t.start(RunningTimer(startUtcMs: clock.ms));
    expect((await t.stop())!.endUtcMs - sh(10, 14, 40), 300000); // 开始 14:40，马上结束也记 5 分钟
  });

  test('到点自动结束：按这次的最长；休息过了日界线也不停，到 12 小时停', () async {
    await t.start(RunningTimer(startUtcMs: sh(10, 14), categoryId: 'tc-study', maxMin: 120));
    clock.ms = sh(10, 15, 59);
    expect(await t.settle(), isNull);
    clock.ms = sh(10, 20);
    expect(await t.settle(), isNotNull);
    expect(await saved(), [(sh(10, 14), sh(10, 16), 'tc-study')]);
    expect(await t.running(), isNull);

    clock.ms = sh(10, 23);
    await t.start(RunningTimer(startUtcMs: clock.ms, categoryId: 'tc-rest', maxMin: 720));
    clock.ms = sh(11, 7, 32);
    expect(await t.settle(), isNull);
    clock.ms = sh(11, 13);
    expect(await t.settle(), isNotNull);
    expect((await saved()).last, (sh(10, 23), sh(11, 11), 'tc-rest'));
  });

  test('分类的最长：休息默认 12 小时、其它 3 小时，可以改；只收半小时到 12 小时', () async {
    expect([await t.maxFor('tc-rest'), await t.maxFor('tc-fun'), await t.maxFor(null)], [720, 180, 180]);
    await t.setCategoryMax('tc-fun', 360);
    expect([await t.maxFor('tc-fun'), await t.maxFor('tc-rest')], [360, 720]);
    await expectLater(t.setCategoryMax('tc-fun', 750), rejected('max_invalid'));
    await expectLater(t.start(RunningTimer(startUtcMs: sh(10, 14), maxMin: 45)), rejected('max_invalid'));
  });

  test('不收：开始晚于现在、到现在已过上限；开始新的先结束正在计的', () async {
    await expectLater(t.start(RunningTimer(startUtcMs: sh(10, 14, 10))), rejected('timer_future'));
    await expectLater(t.start(RunningTimer(startUtcMs: sh(10, 11))), rejected('timer_too_late'));
    await t.start(RunningTimer(startUtcMs: sh(10, 11), categoryId: 'tc-rest', maxMin: 720));
    clock.ms = sh(10, 14, 30);
    final prev = await t.start(RunningTimer(startUtcMs: clock.ms, categoryId: 'tc-work'));
    expect(prev!.endUtcMs, sh(10, 14, 30));
    expect((await t.running())!.categoryId, 'tc-work');
    expect(await saved(), [(sh(10, 11), sh(10, 14, 30), 'tc-rest')]);
  });

  test('放弃后接着计；结束的撤销 = 删块再接着计；分类删了记成未分类', () async {
    await t.start(RunningTimer(startUtcMs: sh(10, 14), categoryId: 'tc-fun'));
    final gone = await t.discard();
    expect(await t.running(), isNull);
    expect(await t.resume(gone!), isTrue);
    await blocks.deleteCategory('tc-fun');
    clock.ms = sh(10, 15);
    final r = (await t.stop())!;
    expect(await saved(), [(sh(10, 14), sh(10, 15), null)]);
    await blocks.undo(r.undo);
    await t.resume(r.timer);
    expect((await s.q('SELECT 1 FROM time_blocks WHERE deleted_utc_ms IS NULL')), isEmpty);
    expect((await t.running())!.startUtcMs, sh(10, 14));
    await expectLater(t.edit(RunningTimer(startUtcMs: sh(10, 14), categoryId: 'tc-fun')), rejected('category_missing'));
  });

  test('跨日界线的休息：新的一天从入睡那一刻算起，前一天到那一刻为止；没跨的不动', () {
    final d10 = logicalDayWindow('2026-12-10', boundaryMin: 240, tz: 'Asia/Shanghai');
    final night = (start: sh(11, 1, 20), end: sh(11, 8)), nap = (start: sh(10, 13), end: sh(10, 14));
    expect(restShiftedWindow(d10, [night, nap]), (start: d10.start, end: sh(11, 1, 20)));
    final d11 = logicalDayWindow('2026-12-11', boundaryMin: 240, tz: 'Asia/Shanghai');
    expect(restShiftedWindow(d11, [night]), (start: sh(11, 1, 20), end: d11.end));
    expect(restShiftedWindow(d11, [(start: sh(10, 15), end: sh(11, 8))]), d11); // 开始在 12 小时以前：不挪
  });
}
