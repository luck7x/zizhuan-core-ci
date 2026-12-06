// 旧想法回顾（ai-roles A8、§5）：每日批次的挑选规则、当天不换、跨日排除；卡片上的三个按钮与撤销。
import 'dart:math';

import 'package:drift/native.dart';
import 'package:test/test.dart';
import 'package:zizhuan_core/assembly/assembly.dart';
import 'package:zizhuan_core/base/src/clock.dart';
import 'package:zizhuan_core/base/src/ids.dart';
import 'package:zizhuan_core/infra/src/commands/command_log.dart';
import 'package:zizhuan_core/infra/src/db/database.dart';
import 'package:zizhuan_core/infra/src/db/store.dart';
import 'package:zizhuan_core/thoughts/src/commands/resurface.dart';
import 'package:zizhuan_core/thoughts/src/commands/thoughts.dart';

void main() {
  const day = 86400000;
  final now = DateTime.utc(2026, 12, 6, 4).millisecondsSinceEpoch;
  late AppDb db;
  late Store s;
  setUp(() {
    db = assembledDb(NativeDatabase.memory());
    s = assembledStore(db, FakeClock(now), newId: sequentialIds('r'));
  });
  tearDown(() => db.close());

  Future<void> thought(String id, String date, {int ageDays = 100, String resurface = 'normal', bool deleted = false}) => s.x(
      'INSERT INTO thoughts(id, logical_date, sort_utc_ms, source, body, resurface, created_utc_ms, updated_utc_ms, deleted_utc_ms, purge_after_utc_ms) '
      "VALUES (?,?,0,'direct',?,?,?,?,?,?)",
      [id, date, '想法$id', resurface, now - ageDays * day, now - ageDays * day, deleted ? now : null, deleted ? now + day : null]);
  Future<List<String>> ids(String date, [int seed = 1]) async => [for (final r in await todayResurface(s, date, random: Random(seed))) r.thoughtId];

  test('那年今日优先；排除不再出现、已删、不满 7 天、30 天内出现过的；当天不换；第二天这些都在 30 天内出现过 → 少给', () async {
    await thought('year', '2025-12-06');
    await thought('old', '2026-03-01');
    await thought('less', '2026-04-01', resurface: 'less');
    await thought('never', '2026-05-01', resurface: 'never');
    await thought('gone', '2026-05-02', deleted: true);
    await thought('new', '2026-12-03', ageDays: 3);
    await thought('seen', '2026-06-01');
    await s.x("INSERT INTO resurface_batches(id, logical_date, slot, thought_id, created_utc_ms) VALUES ('b0','2026-11-26',0,'seen',0)");

    final first = await ids('2026-12-06');
    expect(first.first, 'year');
    expect(first.toSet(), {'year', 'old', 'less'});
    expect(await ids('2026-12-06', 99), first);
    expect(await ids('2026-12-07'), isEmpty);
  });

  test('少出现 / 不再出现 / 留着：改频率、从卡片上拿掉；撤销两样都回来；同一条不能再点', () async {
    await thought('a', '2026-01-01');
    await thought('b', '2026-02-01', resurface: 'less');
    final cmds = ThoughtCommands(s);
    final items = await todayResurface(s, '2026-12-06', random: Random(1));
    final a = items.firstWhere((i) => i.thoughtId == 'a'), b = items.firstWhere((i) => i.thoughtId == 'b');
    Future<Map<String, Object?>> state() async => {
          for (final r in await s.q('SELECT id, resurface FROM thoughts ORDER BY id')) r['id'] as String: r['resurface'],
          'card': [for (final i in await todayResurface(s, '2026-12-06')) i.thoughtId]..sort(),
        };

    final u = await cmds.setResurface(a.batchId, expectedRevision: a.revision, value: 'never');
    expect(await state(), {'a': 'never', 'b': 'less', 'card': ['b']});
    await expectLater(cmds.setResurface(a.batchId, expectedRevision: a.revision + 1, value: 'less'),
        throwsA(isA<CommandRejected>().having((e) => e.reason, 'reason', 'already_handled')));
    await cmds.undo(u);
    expect(await state(), {'a': 'normal', 'b': 'less', 'card': ['a', 'b']});

    await cmds.setResurface(b.batchId, expectedRevision: b.revision, value: 'normal'); // 留着
    expect(await state(), {'a': 'normal', 'b': 'normal', 'card': ['a']});
  });

  test('批次选定后想法被删 → 卡片上不再显示', () async {
    await thought('a', '2026-01-01');
    expect(await ids('2026-12-06'), ['a']);
    await s.x("UPDATE thoughts SET deleted_utc_ms=1, purge_after_utc_ms=2 WHERE id='a'");
    expect(await ids('2026-12-06'), isEmpty);
  });
}
