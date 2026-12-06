// 大事（docs/milestones-plan.md §4、§5）：命令与前置条件、回执（复合键、提交后才算用过、只能在最外层）、时间块的大事关联、
// 时长与 12 周、大事的卡片、卡片上的大事名、和 TA 有关的大事、标题记忆。全部虚构。
import 'package:drift/native.dart';
import 'package:test/test.dart';
import 'package:zizhuan_core/assembly/assembly.dart';
import 'package:zizhuan_core/base/src/clock.dart';
import 'package:zizhuan_core/base/src/ids.dart';
import 'package:zizhuan_core/base/src/tz.dart';
import 'package:zizhuan_core/infra/src/commands/command_log.dart';
import 'package:zizhuan_core/infra/src/db/database.dart';
import 'package:zizhuan_core/infra/src/db/store.dart';
import 'package:zizhuan_core/people/src/read/person_cards.dart';
import 'package:zizhuan_core/time/src/commands/big_events.dart';
import 'package:zizhuan_core/time/src/commands/time_blocks.dart';
import 'package:zizhuan_core/time/src/domain/weeks.dart';
import 'package:zizhuan_core/time/src/read/big_events.dart';
import '../support/people_source.dart' show markObserved;

const tz = 'Asia/Shanghai', red = 0xFFE0576A, blue = 0xFF0F83DE;

void main() {
  late AppDb db;
  late Store s;
  late BigEventCommands e;
  late TimeCommands t;
  // 2026-11-25 是周三；上海 = UTC+8，日界线 4:00
  int at(int day, int h, [int m = 0]) => DateTime.utc(2026, 11, day, h - 8, m).millisecondsSinceEpoch;
  Matcher rejected(String reason) => throwsA(isA<CommandRejected>().having((x) => x.reason, 'reason', reason));
  Future<Map<String, Object?>> row(String id) async => (await s.q('SELECT * FROM big_events WHERE id=?', [id])).single;
  Future<List<BigEventSummary>> list({String today = '2026-11-25'}) => readBigEvents(s, today: today, boundaryMin: 240, tz: tz);

  setUpAll(initTimeZones);
  setUp(() {
    db = assembledDb(NativeDatabase.memory());
    s = assembledStore(db, FakeClock(at(25, 12)), newId: sequentialIds('x'));
    e = BigEventCommands(s);
    t = TimeCommands(s);
  });
  tearDown(() => db.close());

  test('新建：去首尾空白、按码点 ≤ 20、未删的不重名、说明 ≤ 200、日期与颜色合法；排到最后', () async {
    final (a, _) = await e.create('  写论文 ', color: red, startedDate: '2026-11-01');
    final (b, _) = await e.create('搬家', note: ' 月底前 ', color: blue, startedDate: '2026-11-20');
    expect([(await row(a))['name'], (await row(a))['status'], (await row(b))['note'], (await row(b))['sort_order']], ['写论文', 'active', '月底前', 1]);
    await expectLater(e.create('写论文', color: red, startedDate: '2026-11-01'), rejected('name_taken'));
    await expectLater(e.create(' ', color: red, startedDate: '2026-11-01'), rejected('name_empty'));
    await expectLater(e.create('长' * 21, color: red, startedDate: '2026-11-01'), rejected('name_too_long'));
    await expectLater(e.create('x', note: '长' * 201, color: red, startedDate: '2026-11-01'), rejected('note_too_long'));
    await expectLater(e.create('x', color: red, startedDate: '2026/11/01'), rejected('date_invalid'));
    await expectLater(e.create('x', color: 0x00FFFFFF, startedDate: '2026-11-01'), rejected('color_invalid'));
  });

  test('改名、结束 / 重新开始：带版本号；结束日不早于开始日；撤销写回旧值；名字已被占用时撤销改名拒绝', () async {
    final (a, _) = await e.create('写论文', color: red, startedDate: '2026-11-10');
    await expectLater(e.edit(a, expectedRevision: 9, name: '论文'), rejected('stale'));
    expect(await e.edit(a, expectedRevision: 1, name: '写论文'), isNull, reason: '没变');
    final rename = (await e.edit(a, expectedRevision: 1, name: '论文'))!;
    await e.create('写论文', color: blue, startedDate: '2026-11-11'); // 旧名字被新大事用了
    await expectLater(e.undo(rename), rejected('name_taken'));
    await expectLater(e.end(a, expectedRevision: 2, date: '2026-11-09'), rejected('end_before_start'));
    final end = await e.end(a, expectedRevision: 2, date: '2026-11-24');
    expect([(await row(a))['status'], (await row(a))['ended_date']], ['ended', '2026-11-24']);
    await expectLater(e.end(a, expectedRevision: 3, date: '2026-11-25'), rejected('not_active'));
    await e.undo(end);
    expect([(await row(a))['status'], (await row(a))['ended_date'], (await row(a))['revision']], ['active', null, 4]);
    await expectLater(e.undo(end), rejected('already_undone'));
    await expectLater(e.reopen(a, expectedRevision: 4), rejected('not_ended'));
  });

  test('删除是软删：名字可再用；撤销删除时名字被占用就拒绝；块与卡片关联原样保留', () async {
    final (a, _) = await e.create('搬家', color: red, startedDate: '2026-11-10');
    final (blockId, _) = await t.createBlock(title: '打包', startUtcMs: at(25, 9), endUtcMs: at(25, 10), tz: tz, bigEventId: a);
    final del = await e.delete(a, expectedRevision: 1);
    expect(await list(), isEmpty);
    expect((await s.q('SELECT big_event_id FROM time_blocks WHERE id=?', [blockId])).single['big_event_id'], a, reason: '引用照留');
    final (b, _) = await e.create('搬家', color: blue, startedDate: '2026-11-25');
    await expectLater(e.undo(del), rejected('name_taken'));
    await e.delete(b, expectedRevision: 1);
    await e.undo(del);
    expect([for (final x in await list()) '${x.name}|${x.totalMs ~/ 60000}'], ['搬家|60']);
  });

  test('排序：与相邻交换，头尾返回 null；撤销两行一起回去，任何一行后来改过就拒绝', () async {
    final (a, _) = await e.create('A', color: red, startedDate: '2026-11-01');
    final (b, _) = await e.create('B', color: red, startedDate: '2026-11-01');
    expect(await e.move(a, -1), isNull);
    final m = (await e.move(b, -1))!;
    expect([for (final x in await list()) x.name], ['B', 'A']);
    await e.undo(m);
    expect([for (final x in await list()) x.name], ['A', 'B']);
    final m2 = (await e.move(b, -1))!;
    await e.edit(a, expectedRevision: 4, note: '改过');
    await expectLater(e.undo(m2), rejected('later_changes'));
  });

  test('撤销新建：已有块或卡片挂着它就拒绝（in_use），否则软删', () async {
    final (a, ua) = await e.create('跑步', color: red, startedDate: '2026-11-25');
    final (blockId, _) = await t.createBlock(title: '晨跑', startUtcMs: at(25, 7), endUtcMs: at(25, 8), tz: tz, bigEventId: a);
    await expectLater(e.undo(ua), rejected('in_use'));
    await t.deleteBlock(blockId);
    await e.undo(ua);
    expect((await row(a))['deleted_utc_ms'], isNotNull);
  });

  test('回执：复合键行的撤销；卡片彻底删除后撤销移出 → later_changes；只能在最外层；提交钩子失败后可重试', () async {
    final (a, _) = await e.create('考研', color: red, startedDate: '2026-11-01');
    final card = await cardCommands(s).writeCard('今天背了单词。', inputUtcMs: at(25, 9), autoAnalyze: false);
    await s.x("INSERT INTO card_event_links (card_id, big_event_id, source, state, basis_card_revision, created_utc_ms, updated_utc_ms) "
        "VALUES (?, ?, 'user', 'linked', 1, 1, 1)", [card, a]);
    await expectLater(e.removeCard(card, a, expectedRevision: 2), rejected('stale'));
    final u = await e.removeCard(card, a, expectedRevision: 1);
    expect(await readBigEventCards(s, a), isEmpty);
    await expectLater(s.tx(() => e.undo(u)), throwsStateError);
    await e.undo(u);
    expect([for (final x in await readBigEventCards(s, a)) '${x.cardId}|${x.revision}'], ['$card|3']);
    final u2 = await e.removeCard(card, a, expectedRevision: 3);
    await cardCommands(s).deleteCard(card);
    await cardCommands(s).purgeCard(card);
    await expectLater(e.undo(u2), rejected('later_changes'));

    // 提交钩子失败：整笔回滚，回执还能用
    var fail = true;
    final hooked = Store(db, FakeClock(at(25, 12)), newId: sequentialIds('y'), beforeCommit: [(_) async {
      if (fail) throw StateError('钩子失败');
    }]);
    final (b, _) = await e.create('练琴', color: red, startedDate: '2026-11-01');
    final del = await e.delete(b, expectedRevision: 1);
    final h = BigEventCommands(hooked);
    await expectLater(h.undo(del), throwsStateError);
    expect((await row(b))['deleted_utc_ms'], isNotNull, reason: '回滚了');
    fail = false;
    await h.undo(del);
    expect((await row(b))['deleted_utc_ms'], isNull);
  });

  test('时间块的大事：新选择必须进行中且未删；关联没变时历史块照常保存；撤销连带恢复关联', () async {
    final (a, _) = await e.create('写论文', color: red, startedDate: '2026-11-01');
    final (b, _) = await e.create('旧项目', color: blue, startedDate: '2026-10-01');
    final (blockId, _) = await t.createBlock(title: '写第三章', startUtcMs: at(25, 9), endUtcMs: at(25, 11), tz: tz, bigEventId: b);
    await e.end(b, expectedRevision: 1, date: '2026-11-20');
    // 历史块关联到已结束的大事：改标题照常
    await t.updateBlock(blockId, title: '写第三章（改）', startUtcMs: at(25, 9), endUtcMs: at(25, 11), bigEventId: b);
    await expectLater(t.createBlock(title: 'x', startUtcMs: at(25, 12), endUtcMs: at(25, 13), tz: tz, bigEventId: b), rejected('big_event_unavailable'));
    await expectLater(t.createBlock(title: 'x', startUtcMs: at(25, 12), endUtcMs: at(25, 13), tz: tz, bigEventId: 'nope'), rejected('big_event_unavailable'));
    final u = (await t.updateBlock(blockId, title: '写第三章（改）', startUtcMs: at(25, 9), endUtcMs: at(25, 11), bigEventId: a))!;
    expect((await s.q('SELECT big_event_id FROM time_blocks WHERE id=?', [blockId])).single['big_event_id'], a);
    await t.undo(u);
    expect((await s.q('SELECT big_event_id FROM time_blocks WHERE id=?', [blockId])).single['big_event_id'], b);
    expect(await rememberedBigEvent(s, '写第三章（改）'), isNull, reason: '它的大事已结束');
    await t.createBlock(title: '读文献', startUtcMs: at(24, 9), endUtcMs: at(24, 10), tz: tz, bigEventId: a);
    expect([await rememberedBigEvent(s, ' 读文献 '), await rememberedBigEvent(s, '别的')], [a, null]);
  });

  test('自然周：周一日界线起、半开区间；跨周的块按交集分开；并行块相加；共 N 小时 = 全部历史', () async {
    final w = weekWindows('2026-11-29', weeks: 2, boundaryMin: 240, tz: tz); // 11-29 是周日
    expect([for (final x in w) x.monday], ['2026-11-16', '2026-11-23']);
    expect(w.last.start, at(23, 4));
    expect(w.last.end, at(30, 4));
    final (a, _) = await e.create('写论文', color: red, startedDate: '2026-01-01');
    Future<void> block(int start, int end) => t.createBlock(title: 'b', startUtcMs: start, endUtcMs: end, tz: tz, bigEventId: a);
    await block(at(23, 3), at(23, 5)); // 跨周一 4:00：上周 1 小时、这周 1 小时
    await block(at(25, 9), at(25, 10));
    await block(at(25, 9), at(25, 11)); // 并行
    await block(DateTime.utc(2026, 1, 5, 2).millisecondsSinceEpoch, DateTime.utc(2026, 1, 5, 3).millisecondsSinceEpoch); // 12 周以前
    final x = (await list()).single;
    expect([x.weeks.length, x.weekMs ~/ 60000, x.weeks[10] ~/ 60000, x.totalMs ~/ 60000], [12, 240, 60, 360]);
    final (gone, _) = await t.createBlock(title: 'b', startUtcMs: at(24, 9), endUtcMs: at(24, 10), tz: tz, bigEventId: a);
    await t.deleteBlock(gone);
    expect((await list()).single.weekMs ~/ 60000, 240, reason: '删掉的块不计');
  });

  test('列表：进行中在前（按排序），已结束在后（结束日新的在前）；卡片数只算 linked、未删卡片', () async {
    final (a, _) = await e.create('A', color: red, startedDate: '2026-01-01');
    final (b, _) = await e.create('B', color: red, startedDate: '2026-01-01');
    final (c, _) = await e.create('C', color: red, startedDate: '2026-01-01');
    await e.end(a, expectedRevision: 1, date: '2026-03-01');
    await e.end(b, expectedRevision: 1, date: '2026-05-01');
    final card1 = await cardCommands(s).writeCard('一', inputUtcMs: at(24, 9), autoAnalyze: false);
    final card2 = await cardCommands(s).writeCard('二', inputUtcMs: at(25, 9), autoAnalyze: false);
    for (final (card, state) in [(card1, 'linked'), (card2, 'removed')]) {
      await s.x('INSERT INTO card_event_links (card_id, big_event_id, source, state, basis_card_revision, created_utc_ms, updated_utc_ms) '
          "VALUES (?, ?, 'migrated', ?, 1, 1, 1)", [card, c, state]);
    }
    expect([for (final x in await list()) '${x.name}|${x.status}|${x.cards}'], ['C|active|1', 'B|ended|0', 'A|ended|0']);
    expect([for (final x in (await bigEventsOfCards(s, [card1, card2]))[card1]!) x.name], ['C']);
    expect((await bigEventsOfCards(s, [card2]))[card2], isNull, reason: '移出的不显示');
    await cardCommands(s).deleteCard(card1);
    expect([(await list()).first.cards, await readBigEventCards(s, c)], [0, isEmpty]);
  });

  test('和 TA 有关的大事：TA（含合并进来的人）出现过的卡片 ∩ 大事的 linked 卡片，按不同卡计数', () async {
    final (a, _) = await e.create('搬家', color: red, startedDate: '2026-01-01');
    final (b, _) = await e.create('写论文', color: red, startedDate: '2026-01-01');
    final cards = [for (final x in ['一', '二', '三']) await cardCommands(s).writeCard(x, inputUtcMs: at(25, 9), autoAnalyze: false)];
    for (final (id, name, into) in [('p1', '小王', null), ('p2', '王', 'p1')]) {
      await s.x('INSERT INTO people (id, display_name, palette_id, merged_into, confirmed_utc_ms) VALUES (?, ?, 0, ?, 1)', [id, name, into]);
    }
    for (final (card, person) in [(cards[0], 'p1'), (cards[1], 'p2'), (cards[1], 'p1')]) {
      await markObserved(s, card);
      await s.x("INSERT INTO card_people (id, card_id, card_revision, observation_id, person_id, role, surface, source) VALUES (?, ?, 1, 'obs', ?, 'participant', '小王', 'ai')",
          [s.newId(), card, person]);
    }
    for (final (card, ev) in [(cards[0], a), (cards[1], a), (cards[1], b), (cards[2], b)]) {
      await s.x('INSERT INTO card_event_links (card_id, big_event_id, source, state, basis_card_revision, created_utc_ms, updated_utc_ms) '
          "VALUES (?, ?, 'migrated', 'linked', 1, 1, 1)", [card, ev]);
    }
    final mine = await personCardIds(s, 'p1');
    expect(mine, {cards[0], cards[1]});
    expect([for (final x in await bigEventsAmongCards(s, mine)) '${x.name}|${x.cards}'], ['搬家|2', '写论文|1']);
  });
}
