// 计时（commands/timer.dart）：开始 / 结束取整、最长 3 小时与不跨天、睡觉不受限、到点自动结束、放弃与接着计；"睡觉"预设只补一次。
import 'package:drift/native.dart';
import 'package:test/test.dart';
import 'package:zizhuan_core/assembly/assembly.dart';
import 'package:zizhuan_core/base/src/clock.dart';
import 'package:zizhuan_core/base/src/ids.dart';
import 'package:zizhuan_core/base/src/tz.dart';
import 'package:zizhuan_core/infra/src/commands/command_log.dart';
import 'package:zizhuan_core/infra/src/db/database.dart';
import 'package:zizhuan_core/infra/src/db/store.dart';
import 'package:zizhuan_core/time/src/commands/preset_colors.dart';
import 'package:zizhuan_core/time/src/commands/time_blocks.dart';
import 'package:zizhuan_core/time/src/commands/timer.dart';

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

  test('上限：3 小时；不过这一天的日界线（4:00）；睡觉 24 小时', () {
    int cap(int start, {bool sleep = false}) => timerCapMs(start, sleep: sleep, boundaryMin: 240, tz: 'Asia/Shanghai');
    expect(cap(sh(10, 14)), sh(10, 17));
    expect(cap(sh(11, 2, 30)), sh(11, 4)); // 凌晨 2:30 还算 10 日，到 4:00 为止
    expect(cap(sh(10, 23), sleep: true), sh(11, 23));
    expect([isSleepCategory('sleep', '休息一下'), isSleepCategory(null, '午睡'), isSleepCategory('rest', '休息')], [true, true, false]);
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

  test('到点自动结束：3 小时；睡觉过了半夜也不停', () async {
    await t.start(RunningTimer(startUtcMs: sh(10, 14), categoryId: 'tc-study'));
    clock.ms = sh(10, 16, 59);
    expect(await t.settle(), isNull);
    clock.ms = sh(10, 20);
    expect(await t.settle(), isNotNull);
    expect(await saved(), [(sh(10, 14), sh(10, 17), 'tc-study')]);
    expect(await t.running(), isNull);

    clock.ms = sh(10, 23);
    await t.start(RunningTimer(startUtcMs: clock.ms, categoryId: 'tc-sleep'));
    clock.ms = sh(11, 7, 32);
    expect(await t.settle(), isNull);
    expect((await t.stop())!.endUtcMs, sh(11, 7, 30));
  });

  test('不收：开始晚于现在、到现在已过上限；开始新的先结束正在计的', () async {
    await expectLater(t.start(RunningTimer(startUtcMs: sh(10, 14, 10))), rejected('timer_future'));
    await expectLater(t.start(RunningTimer(startUtcMs: sh(10, 11))), rejected('timer_too_late'));
    await t.start(RunningTimer(startUtcMs: sh(10, 11), categoryId: 'tc-sleep')); // 睡觉不受 3 小时限制
    clock.ms = sh(10, 14, 30);
    final prev = await t.start(RunningTimer(startUtcMs: clock.ms, categoryId: 'tc-work'));
    expect(prev!.endUtcMs, sh(10, 14, 30));
    expect((await t.running())!.categoryId, 'tc-work');
    expect(await saved(), [(sh(10, 11), sh(10, 14, 30), 'tc-sleep')]);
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

  test('"睡觉"预设：新装就有；已装的补一次，删掉不复活；已有同名分类就认它', () async {
    Future<List<String>> sleepIds() async => [for (final r in await s.q("SELECT id FROM time_categories WHERE preset_key='sleep'")) r['id'] as String];
    expect(await sleepIds(), ['tc-sleep']);
    expect(await addSleepPreset(s), isFalse);

    Future<void> asOldInstall() async {
      await s.x("DELETE FROM time_categories WHERE preset_key='sleep'");
      await s.x("DELETE FROM settings WHERE name='preset_sleep_added'");
    }

    await asOldInstall();
    expect(await addSleepPreset(s), isTrue);
    expect(await sleepIds(), ['tc-sleep']);
    await s.x("DELETE FROM time_categories WHERE id='tc-sleep'"); // 用户删了、清理后行也没了
    expect(await addSleepPreset(s), isFalse);
    expect(await sleepIds(), isEmpty);

    await asOldInstall();
    final (mine, _) = await blocks.createCategory('睡觉', 0xFF336699);
    expect(await addSleepPreset(s), isFalse);
    expect(await sleepIds(), [mine]);
  });
}
