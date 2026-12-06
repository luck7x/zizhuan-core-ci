// 通用任务队列与数据库的基本保证（由逐卡识别的 pipeline_test 搬来，改用通用队列）：领取不重复、续租、启动时放回中断的任务；
// 正式运行的后台数据库也一样；界面的 watch 看不到事务的中间状态。
import 'dart:io';

import 'package:drift/drift.dart' show Variable, driftRuntimeOptions;
import 'package:drift/native.dart';
import 'package:test/test.dart';
import 'package:timezone/data/latest.dart' as tzdata;
import 'package:zizhuan_core/assembly/assembly.dart';
import 'package:zizhuan_core/base/src/clock.dart';
import 'package:zizhuan_core/base/src/ids.dart';
import 'package:zizhuan_core/infra/src/db/database.dart';
import 'package:zizhuan_core/infra/src/db/store.dart';
import 'package:zizhuan_core/infra/src/jobs/job_queue.dart';

void main() {
  setUpAll(() {
    tzdata.initializeTimeZones();
    driftRuntimeOptions.dontWarnAboutMultipleDatabases = true;
  });
  tearDownAll(() => driftRuntimeOptions.dontWarnAboutMultipleDatabases = false);

  late AppDb db;
  late Store s;
  late FakeClock clock;
  setUp(() {
    db = assembledDb(NativeDatabase.memory());
    clock = FakeClock(DateTime.utc(2026, 11, 14, 14, 10).millisecondsSinceEpoch);
    s = assembledStore(db, clock, newId: sequentialIds('n'));
  });
  tearDown(() => db.close());

  Future<KindJobQueue> queued(Store s, {String kind = 'day_summary'}) async {
    final queue = KindJobQueue(s, kind: kind);
    await queue.enqueue('2026-11-14', idempotencyKey: '$kind:2026-11-14');
    return queue;
  }

  test('领取是原子的：一个任务只会被领走一次', () async {
    final queue = await queued(s);
    final got = await Future.wait([queue.claim(), queue.claim(), queue.claim()]);
    expect(got.whereType<Row>(), hasLength(1));
  });

  test('续租：有效时延长并返回 true；租约过期后不能再续', () async {
    final queue = await queued(s), job = (await queue.claim())!;
    clock.advance(const Duration(seconds: 40));
    expect(await queue.renew(job), isTrue);
    clock.advance(const Duration(seconds: 40));
    expect(await queue.holds(job), isTrue, reason: '续租后租约到 40s+60s');
    clock.advance(const Duration(seconds: 40));
    expect([await queue.renew(job), await queue.holds(job)], [false, false]);
  });

  test('启动时放回中断的任务：所有种类都管，不用等租约过期；旧执行者失去令牌；没在跑的不动', () async {
    final day = await queued(s), thoughts = await queued(s, kind: 'day_thoughts');
    final info = KindJobQueue(s, kind: 'person_info');
    await info.enqueue('p', idempotencyKey: 'person_info:p');
    final job = (await info.claim())!;
    await info.settle(job, 'retry_wait', error: 'timeout', next: clock.ms + 60000);
    final running = [(await day.claim())!, (await thoughts.claim())!];
    expect([await day.claim(), await thoughts.claim()], [null, null], reason: '租约没过期，别人领不走');
    // —— 进程被杀，立刻重启 ——
    expect(await requeueInterruptedJobs(s), 2);
    expect([await day.holds(running[0]), await thoughts.holds(running[1])], [false, false]);
    expect((await day.claim())!['id'], running[0]['id']);
    expect((await thoughts.claim())!['id'], running[1]['id']);
    expect((await info.jobsFor('p')).single, allOf(containsPair('state', 'retry_wait'), containsPair('next_attempt_utc_ms', clock.ms + 60000)));
  });

  test('后台 isolate 的数据库（正式运行的方式）：并发领取只有一个成功；事务中途抛错整笔回滚', () async {
    final dir = Directory.systemTemp.createTempSync('zz_bg_');
    final bg = assembledDb(NativeDatabase.createInBackground(File('${dir.path}/db')));
    final st = assembledStore(bg, clock, newId: sequentialIds('b'));
    try {
      final queue = await queued(st), card = await cardCommands(st).writeCard('和小张吃饭。');
      final got = await Future.wait([for (var i = 0; i < 5; i++) queue.claim()]);
      expect(got.whereType<Row>(), hasLength(1));
      await expectLater(
          st.tx(() async {
            await st.x("UPDATE cards SET content='改了' WHERE id=?", [card]);
            await st.q('SELECT 1');
            throw StateError('中途失败');
          }),
          throwsStateError);
      expect((await st.q('SELECT content FROM cards')).single['content'], '和小张吃饭。');
    } finally {
      await bg.close();
      dir.deleteSync(recursive: true);
    }
  });

  test('界面的 watch 查询：事务里的中间状态永远看不到；回滚后也不会看到没提交的值', () async {
    final card = await cardCommands(s).writeCard('和小张吃饭。');
    final seen = <String>[];
    final sub = db.customSelect('SELECT content FROM cards WHERE id=?', variables: [Variable<String>(card)], readsFrom: {db.cards})
        .watch()
        .listen((rows) => seen.add(rows.single.data['content'] as String));
    await pumpEventQueue();
    await s.tx(() async {
      await s.x("UPDATE cards SET content='中间状态' WHERE id=?", [card]);
      await pumpEventQueue();
      await s.x("UPDATE cards SET content='提交后的值' WHERE id=?", [card]);
    });
    await pumpEventQueue();
    await expectLater(
        s.tx(() async {
          await s.x("UPDATE cards SET content='会被回滚' WHERE id=?", [card]);
          await pumpEventQueue();
          throw StateError('回滚');
        }),
        throwsStateError);
    await pumpEventQueue();
    await sub.cancel();
    expect(seen.toSet(), {'和小张吃饭。', '提交后的值'});
    expect(seen.last, '提交后的值');
  });
}
