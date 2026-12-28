// 并发数量（docs/progress-plan.md §7）：同一种活几件一起做、合起来不超过上限；后一步等前一步都做完再一起上；只许一件的还是一件；
// 出错的人手散掉不影响别的；调大马上放行、调小做完手上的就收；请求知道自己替哪个任务发的。
import 'dart:async';
import 'dart:math' as math;

import 'package:drift/native.dart';
import 'package:test/test.dart';
import 'package:zizhuan_core/assembly/assembly.dart';
import 'package:zizhuan_core/base/src/clock.dart';
import 'package:zizhuan_core/base/src/ids.dart';
import 'package:zizhuan_core/infra/src/ai/live_calls.dart';
import 'package:zizhuan_core/infra/src/ai/model_route.dart';
import 'package:zizhuan_core/infra/src/db/database.dart';
import 'package:zizhuan_core/infra/src/db/store.dart';
import 'package:zizhuan_core/infra/src/jobs/job_queue.dart';
import 'package:zizhuan_core/infra/src/jobs/workers.dart';
import 'package:zizhuan_core/people/src/portrait/portrait_jobs.dart' show selfWriting;

void main() {
  late AppDb db;
  late Store s;
  late Workers w;
  late bool open;
  final going = <String>[], done = <String>[], jobs = <String?>{};
  var most = 0;

  setUp(() {
    db = assembledDb(NativeDatabase.memory());
    s = assembledStore(db, FakeClock(1000000), newId: sequentialIds('w'));
    open = true;
    most = 0;
    for (final x in [going, done]) {
      x.clear();
    }
    jobs.clear();
    w = Workers(open: () => open, after: () async {}, limit: 4);
  });
  tearDown(() => db.close());

  Future<void> add(String kind, int n) async {
    for (var i = 0; i < n; i++) {
      await KindJobQueue(s, kind: kind).enqueue('$kind$i', idempotencyKey: '$kind$i');
    }
  }

  /// 领一件、做 [ms] 毫秒、收场。
  Future<bool> work(String kind, {int ms = 20}) async {
    final q = KindJobQueue(s, kind: kind), job = await q.claim();
    if (job == null) return false;
    going.add(kind);
    most = math.max(most, going.length);
    final call = liveCalls.begin('person_portrait_v3');
    jobs.add(call.jobId);
    expect(call.jobId, job['id'], reason: '这个请求是替这件事发的');
    await Future<void>.delayed(Duration(milliseconds: ms));
    liveCalls.end(call);
    going.remove(kind);
    done.add(job['subject_id'] as String);
    await q.settle(job, 'done');
    return true;
  }

  test('同一种活几件一起做，不超过上限，全部做完', () async {
    await add('day_relations', 10);
    w.start('network', () => work('day_relations'));
    await w.drain();
    expect((done.length, most), (10, 4));
    expect(jobs.length, 10);
  });

  test('只许一件的一件一件来；别的活再忙，每种活也至少有一个人手；合起来不超过上限太多', () async {
    await add('person_info', 3);
    await add('day_relations', 6);
    var alone = 0, mostAlone = 0;
    w.start('network', () => work('day_relations'));
    w.start('person', () async {
      mostAlone = math.max(mostAlone, ++alone);
      final did = await work('person_info');
      alone--;
      return did;
    }, single: true);
    await w.drain();
    expect((done.length, mostAlone), (9, 1));
    expect(most, lessThanOrEqualTo(5));
  });

  test('后一步等前一步都做完；排出来以后也是几件一起', () async {
    await add('day_relations', 3);
    var stories = false;
    w.start('network', () async {
      if (await work('day_relations')) return true;
      if ((await s.q("SELECT 1 FROM processing_jobs WHERE kind='day_relations' AND state='running'")).isNotEmpty) return false;
      if (!stories) {
        stories = true;
        most = 0;
        await add('relation_reconcile', 6);
      }
      return work('relation_reconcile');
    });
    await w.drain();
    expect(done.take(3).every((x) => x.startsWith('day_relations')), isTrue);
    expect((done.length, most), (9, 4));
  });

  test('一个人手出错散掉，别的照做；停下以后不再领新的', () async {
    await add('day_relations', 8);
    var n = 0;
    w.start('network', () async {
      if (++n == 2) throw StateError('坏了');
      final did = await work('day_relations');
      if (done.length == 4) open = false;
      return did;
    });
    await w.drain();
    expect(done.length, inInclusiveRange(4, 7));
  });

  test('调小：做完手上的就收；调大：再叫就多上几个', () async {
    await add('day_relations', 12);
    w.start('network', () => work('day_relations', ms: 40));
    await Future<void>.delayed(const Duration(milliseconds: 30));
    expect(going.length, 4);
    w.limit = 1;
    await Future<void>.delayed(const Duration(milliseconds: 70));
    expect(going.length, 1);
    w.limit = 6;
    w.start('network', () => work('day_relations', ms: 40));
    await w.drain();
    expect((done.length, most), (12, 6));
  });

  test('请求的名额：调大马上放行排队的', () async {
    resetModelRoute();
    modelRoute.concurrency = 1;
    final hold = Completer<void>();
    var now = 0, top = 0;
    Future<void> one() => modelRoute.slot('h', () async {
          top = math.max(top, ++now);
          await hold.future;
          now--;
        });
    final all = [for (var i = 0; i < 5; i++) one()];
    await Future<void>.delayed(Duration.zero);
    expect(top, 1);
    modelRoute.concurrency = 3;
    await Future<void>.delayed(Duration.zero);
    expect(top, 3);
    hold.complete();
    await Future.wait(all);
    expect(top, 3);
    resetModelRoute();
    expect(modelRoute.concurrency, 4);
  });

  test('正在写自画像时，别人的画像先等着', () async {
    await s.x("INSERT INTO people (id, display_name, palette_id, is_self, confirmed_utc_ms) VALUES ('me','我',0,1,1), ('pa','程野',1,0,1)");
    final q = KindJobQueue(s, kind: 'person_portrait');
    await q.enqueue('me', idempotencyKey: 'a');
    expect(await selfWriting(s), isFalse);
    final job = (await q.claim())!;
    expect(await selfWriting(s), isTrue);
    await q.settle(job, 'done');
    expect(await selfWriting(s), isFalse);
  });
}
