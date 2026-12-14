// 旧事件线 → 大事的冻结转换器（docs/milestones-plan.md §6）：大事的名字、说明、状态、日期；卡片关联按最终有效结果，
// 归档线 / 回收站卡冻结重算、未归档线以投影为准，移出只认明确的用户拒绝。
// 事件线的表在 v13 已删、逐卡识别的表在 v18 已删：在停在 v14 的库上（support/legacy_db.dart）按 v12 的定义把事件线的表建回来
// （support/legacy_threads.dart），再按旧命令写出的真实行格式写数据；
// 卡片与识别走真实流水线。全部虚构。
import 'dart:convert';

import 'package:test/test.dart';
import 'package:timezone/data/latest.dart' as tzdata;
import 'package:zizhuan_core/assembly/assembly.dart';
import 'package:zizhuan_core/base/src/clock.dart';
import 'package:zizhuan_core/base/src/ids.dart';
import 'package:zizhuan_core/cards/src/cards.dart';
import 'package:zizhuan_core/infra/src/db/database.dart';
import 'package:zizhuan_core/infra/src/db/store.dart';
import 'package:zizhuan_core/time/src/db/big_events_migration.dart';
import 'package:zizhuan_core/people/src/network/relation_card_collaborator.dart';
import 'package:zizhuan_core/time/src/event_card_collaborator.dart';

import '../support/legacy_db.dart';
import '../support/legacy_threads.dart';

void main() {
  setUpAll(tzdata.initializeTimeZones);
  late LegacyDb legacy;
  late AppDb db;
  late Store s;
  late FakeClock clock;
  late CardCommands cards;
  int day(int d, [int h = 12]) => DateTime.utc(2026, 11, d, h - 8).millisecondsSinceEpoch; // 上海时间
  setUp(() async {
    clock = FakeClock(day(18));
    legacy = await LegacyDb.open(clock);
    db = legacy.db;
    await createLegacyThreadTables(db);
    s = assembledStore(db, clock, newId: sequentialIds('m'));
    // v14 的旧库没有 event_days（v21 才有）、relation_days（v22 才有）：挂大事、人际关系的卡片协作者不参与（它们标的是之后要重新挂大事 / 抽关系的日子，和这里的迁移无关）
    cards = CardCommands(s, collaborators: [for (final c in cardCollaborators(s)) if (c is! EventCardCollaborator && c is! RelationCardCollaborator) c]);
  });
  tearDown(() async {
    await db.close();
    legacy.dispose();
  });

  Future<String> publish(String text) => writeLegacyCard(s, text: text); // 逐卡识别过的旧卡：一件事

  Future<String> event(String card) async => (await s.q('SELECT event_key FROM events WHERE card_id=? ORDER BY ordinal', [card])).first['event_key'] as String;
  Future<String> runOf(String card) async => (await s.q('SELECT current_run_id FROM cards WHERE id=?', [card])).single['current_run_id'] as String;
  Future<void> thread(String id, String title, {String status = 'active', int? started, int? archived, String? summary}) => s.x(
      'INSERT INTO threads (id, title, summary, status, started_utc_ms, created_utc_ms, archived_utc_ms) VALUES (?, ?, ?, ?, ?, ?, ?)',
      [id, title, summary, status, started, day(1), archived]);
  Future<void> history(String id, String status, int at) => s.x(
      "INSERT INTO thread_status_history (id, thread_id, status, effective_utc_ms, recorded_utc_ms, source) VALUES (?, ?, ?, ?, ?, 'user')",
      [s.newId(), id, status, at, at]);
  // 旧命令写下的人工覆盖：归入 set {state:linked}、移出 delete、改归时原线 set {state:rejected}、标关键 set {is_key}
  Future<String> override(String card, String eventKey, String threadId, String op, [Map<String, Object?>? value]) async {
    final id = s.newId();
    await s.x('INSERT INTO user_overrides (id, card_id, base_revision, target_kind, event_key, thread_id, operation, value_json, created_utc_ms) '
        "VALUES (?, ?, 1, 'thread_link', ?, ?, ?, ?, ?)", [id, card, eventKey, threadId, op, value == null ? null : jsonEncode(value), clock.ms++]);
    return id;
  }

  // 旧投影（thread_event_links）：每个（事件, 线）一行
  Future<void> projected(String eventKey, String threadId, String state, {String via = 'manual'}) async {
    await s.x('DELETE FROM thread_event_links WHERE thread_id=? AND event_key=?', [threadId, eventKey]);
    await s.x('INSERT INTO thread_event_links (id, thread_id, event_key, state, via) VALUES (?, ?, ?, ?, ?)', [s.newId(), threadId, eventKey, state, via]);
  }

  Future<void> link(String card, String threadId) async {
    final e = await event(card);
    await override(card, e, threadId, 'set', {'state': 'linked', 'kind': 'progress'});
    await projected(e, threadId, 'linked');
  }

  Future<void> output(String card, int at, List<Map<String, Object?>> links) async => s.x(
      'INSERT INTO thread_resolution_outputs (id, card_id, source_run_id, context_hash, payload_json, created_utc_ms) VALUES (?, ?, ?, ?, ?, ?)',
      [s.newId(), card, await runOf(card), 'h', jsonEncode({'links': links}), at]);
  // 归档：旧投影随之重建掉这条线的链接
  Future<void> archive(String threadId, int at) async {
    await s.x('UPDATE threads SET archived_utc_ms=? WHERE id=?', [at, threadId]);
    await s.x('DELETE FROM thread_event_links WHERE thread_id=?', [threadId]);
  }

  Future<Map<String, String>> linksOf() async {
    final r = await convertThreads(s);
    return {for (final l in r.links) '${l.legacyThreadId}|${l.cardId}': '${l.state}@${l.basisCardRevision}'};
  }

  test('大事：状态四种并成两种、归档软删；只有最终 ended 才有结束日（结束后又开始的为空）；名字重名加后缀不超长、空标题兜底；别名并进说明', () async {
    await thread('t1', '论文', started: day(3, 2)); // 上海 2:00，日界线 4:00 前 → 算前一天
    await thread('t2', '论文', status: 'no_followup');
    await thread('t3', '论文（2）', status: 'paused');
    await thread('t4', '长' * 19 + '尾', status: 'ended');
    await thread('t5', '长' * 19 + '尾');
    await thread('t6', '  ', archived: day(10));
    await thread('t7', '搬家', status: 'active', summary: '月底前搬完');
    await history('t4', 'active', day(2));
    await history('t4', 'ended', day(9));
    await history('t7', 'ended', day(5));
    await history('t7', 'active', day(6)); // 结束后又开始
    await s.x("INSERT INTO thread_aliases (id, thread_id, alias, alias_norm, created_utc_ms) VALUES ('a1', 't7', '搬家', '搬家', 1), ('a2', 't7', '换房子', '换房子', 2)");
    final e = {for (final x in (await convertThreads(s)).events) x.legacyId: x};
    expect([for (final id in ['t1', 't2', 't3', 't4', 't5', 't6', 't7']) e[id]!.name],
        ['论文', '论文（2）', '论文（2）（2）', '长' * 19 + '尾', '长' * 17 + '（2）', '未命名大事', '搬家']);
    expect([for (final id in ['t1', 't2', 't3', 't4', 't6', 't7']) '${e[id]!.status}|${e[id]!.endedDate}'],
        ['active|null', 'active|null', 'active|null', 'ended|2026-11-09', 'active|null', 'active|null']);
    expect([e['t1']!.startedDate, e['t4']!.startedDate, e['t6']!.deletedUtcMs, e['t7']!.note], ['2026-11-02', '2026-11-02', day(10), '月底前搬完 也叫：换房子']);
    expect([for (final x in e.values) x.name.runes.length <= 20].every((x) => x), isTrue);
  });

  test('卡片：投影里 linked 的迁；明确移出的迁成 removed（改归时旧命令对原线写的显式拒绝也算）；只标关键、没有链接的不产生 removed', () async {
    await thread('a', '写论文');
    await thread('b', '搬家');
    final c1 = await publish('写了第三章。'), c2 = await publish('看了房子。'), c3 = await publish('又写了一点。'), c4 = await publish('和房东聊了。');
    await link(c1, 'a');
    await link(c2, 'a');
    await override(c2, await event(c2), 'a', 'delete'); // 明确移出
    await projected(await event(c2), 'a', 'rejected');
    await override(c3, await event(c3), 'a', 'set', {'is_key': true}); // 只标关键：旧投影给它生成默认的 rejected / manual
    await projected(await event(c3), 'a', 'rejected');
    await link(c4, 'a');
    await override(c4, await event(c4), 'a', 'set', {'state': 'rejected'}); // 改归到 b：原线写显式拒绝
    await projected(await event(c4), 'a', 'rejected'); // 同一事件只能有一条 linked
    await link(c4, 'b');
    expect(await linksOf(), {'a|$c1': 'linked@1', 'a|$c2': 'removed@1', 'a|$c4': 'removed@1', 'b|$c4': 'linked@1'});
  });

  test('永久拒绝：没有投影行也迁成 removed；被后来的归入取代就不算', () async {
    await thread('a', '写论文');
    final c1 = await publish('写了第三章。'), c2 = await publish('看了文献。');
    await s.x("INSERT INTO rejection_rules (id, kind, rule_key, rejected_utc_ms) VALUES ('r1', 'thread_link', ?, 1), ('r2', 'thread_link', ?, 1)",
        ['a|${await event(c1)}', 'a|${await event(c2)}']);
    await link(c2, 'a');
    expect(await linksOf(), {'a|$c1': 'removed@1', 'a|$c2': 'linked@1'});
  });

  test('归档线：链接行已被重建删掉，按归档前的人工归属与解析输出冻结重算；归档后同一轮次的新输出不影响；没有有效人工依据的 manual 输出不复活', () async {
    await thread('a', '旧项目');
    await thread('other', '别的');
    final c1 = await publish('做了旧项目。'), c2 = await publish('开了个会。'), c3 = await publish('又开了会。');
    await link(c1, 'a'); // 人工归入
    await output(c2, day(10), [{'event_key': await event(c2), 'thread_id': 'a', 'state': 'linked', 'via': 'decision'}]);
    await output(c3, day(10), [{'event_key': await event(c3), 'thread_id': 'a', 'state': 'linked', 'via': 'manual'}]); // 人工归入已撤销
    await archive('a', day(12));
    await output(c2, day(13), [{'event_key': await event(c2), 'thread_id': 'other', 'state': 'linked', 'via': 'decision'}]);
    final l = await linksOf();
    expect([l['a|$c1'], l['a|$c2'], l['a|$c3']], ['linked@1', 'linked@1', null]);
    expect((await convertThreads(s)).events.firstWhere((x) => x.legacyId == 'a').deletedUtcMs, day(12));
  });

  test('手动归入 → 撤销 → 归档：不复活', () async {
    await thread('a', '旧项目');
    final c = await publish('做了旧项目。');
    final o = await override(c, await event(c), 'a', 'set', {'state': 'linked', 'kind': 'progress'});
    await s.x('UPDATE user_overrides SET revoked_utc_ms=? WHERE id=?', [clock.ms, o]); // 撤销
    await archive('a', day(19));
    expect(await linksOf(), isEmpty);
  });

  test('回收站里的卡、改了还没重新识别的卡：投影照样保留以投影为准；回收站卡再冻结重算（依据版本 = 那次识别的版本）', () async {
    await thread('a', '写论文');
    final c1 = await publish('写了第三章。'), c2 = await publish('写了第四章。'), c3 = await publish('写了第五章。');
    await link(c1, 'a');
    await link(c2, 'a');
    await override(c3, await event(c3), 'a', 'set', {'state': 'linked', 'kind': 'progress'}); // 只有人工归入，投影已被清掉
    await cards.deleteCard(c1);
    await cards.deleteCard(c3);
    await s.x("UPDATE cards SET content='写了第四章，改了一句。', revision=2 WHERE id=?", [c2]); // 改了还没重新识别（v14 的库，直接改行）
    expect(await linksOf(), {'a|$c1': 'linked@1', 'a|$c2': 'linked@1', 'a|$c3': 'linked@1'});
  });
}
