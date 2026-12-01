// 逐卡识别 → 按天认人的冻结转换器（docs/extraction-retire-plan.md §5.1–5.3）：跳过原因、卡片状态、只针对一段的纠正、关系。
// 认人输入与重建的对拍见 convert_parity_test.dart。全部虚构；数据直接写库，覆盖历史里可能出现的各种行。
import 'dart:convert';

import 'package:drift/native.dart';
import 'package:test/test.dart';
import 'package:timezone/data/latest.dart' as tzdata;
import 'package:zizhuan_core/assembly/assembly.dart';
import 'package:zizhuan_core/base/src/clock.dart';
import 'package:zizhuan_core/base/src/ids.dart';
import 'package:zizhuan_core/infra/src/db/database.dart';
import 'package:zizhuan_core/infra/src/db/store.dart';
import 'package:zizhuan_core/legacy/extraction/src/ai/extract_v3_assets.dart';
import 'package:zizhuan_core/legacy/extraction/src/pipeline/runner.dart';
import 'package:zizhuan_core/people/src/db/card_people_source_migration.dart';
import 'package:zizhuan_core/people/src/domain/identity.dart';
import 'package:zizhuan_core/people/src/pipeline/day_people_jobs.dart';
import 'package:zizhuan_core/people/src/projection/card_people_source.dart';

import '../legacy/extraction/pipeline_test.dart' show FakeExtractor;
import '../support/convert_check.dart';
import '../support/convert_samples.dart';
import 'people_test.dart' show extraction, person, mention;

void main() {
  setUpAll(tzdata.initializeTimeZones);
  late AppDb db;
  late Store s;
  late FakeClock clock;
  setUp(() {
    db = assembledDb(NativeDatabase.memory());
    clock = FakeClock(DateTime.utc(2026, 11, 30, 4).millisecondsSinceEpoch); // 上海 12:00
    s = assembledStore(db, clock, newId: sequentialIds('n'));
  });
  tearDown(() => db.close());

  /// 发布一张卡：每段一句，每段都提到小张。[daysAgo] = 记录时间往前几天。
  Future<String> publish([int segments = 1, int daysAgo = 0]) async {
    final text = [for (var i = 0; i < segments; i++) '小张来了$i次。'].join();
    final card = await cardCommands(s).writeCard(text, inputUtcMs: s.now - daysAgo * 86400000);
    final fx = FakeExtractor()
      ..script.add((_) => (error: null, raw: extraction(text, [person('p', '小张')], [for (var i = 0; i < segments; i++) [mention('p')]])));
    expect(await Runner(s, fx, extractV3Schema).runNext(), RunResult.done);
    return card;
  }

  Future<String> runOf(String card) async => (await s.q('SELECT current_run_id FROM cards WHERE id=?', [card])).single['current_run_id'] as String;

  test('跳过的卡各自有原因，不影响别的卡；没识别过的不在结果里', () async {
    final good = await publish(2), gone = await publish();
    await cardCommands(s).deleteCard(gone);
    final never = await cardCommands(s).writeCard('没识别过。', autoAnalyze: false);
    final outdated = await publish();
    await s.x('UPDATE cards SET revision=2 WHERE id=?', [outdated]);
    final noTime = await publish();
    await s.x("DELETE FROM run_outputs WHERE run_id=? AND stage='time'", [await runOf(noTime)]);
    final broken = [for (var i = 0; i < 8; i++) await publish(2)];
    await s.x("UPDATE run_outputs SET payload_json='不是 JSON' WHERE run_id=? AND stage='extract'", [await runOf(broken[0])]);
    await s.x('DELETE FROM events WHERE card_id=? AND ordinal=1', [broken[1]]); // 段与事件对不上
    await s.x("UPDATE cards SET content='正文被换掉了。' WHERE id=?", [broken[2]]);
    await s.x("UPDATE run_outputs SET payload_json='{}' WHERE run_id=? AND stage='extract'", [await runOf(broken[3])]); // 缺字段
    final text = (await s.q('SELECT content FROM cards WHERE id=?', [broken[4]])).single['content'] as String;
    await s.x("INSERT INTO user_overrides (id, card_id, base_revision, target_kind, operation, value_json, created_utc_ms) VALUES ('seg', ?, 1, 'segmentation', 'set', ?, 1)",
        [broken[4], jsonEncode({'boundaries': [{'event_key': 'k', 'anchor_start': 1, 'anchor_end': text.length, 'anchor_text': text}]})]);

    await s.x("UPDATE run_outputs SET payload_json=json_set(payload_json, '\$.events[0].segment', 9) WHERE run_id=? AND stage='extract'", [await runOf(broken[5])]);
    // 文本列里存了二进制（SQLite 不拦）。直接写库，不触发搜索索引的提交钩子
    await db.customStatement("UPDATE run_outputs SET payload_json=x'7B7D' WHERE run_id='${await runOf(broken[6])}' AND stage='time'");
    await db.customStatement("UPDATE cards SET content=x'E5B08F' WHERE id='${broken[7]}'");

    final result = await convertCardPeople(s);
    expect({for (final c in result.cards) c.cardId: c.source.segments.length}, {good: 2, gone: 1});
    expect(result.skipped, {outdated: 'outdated', noTime: 'outputs', 
      for (final (i, reason) in ['json', 'mismatch', 'mismatch', 'shape', 'mismatch', 'mismatch', 'shape', 'shape'].indexed) broken[i]: reason});
    expect(result.skipped, isNot(contains(never)));
    final first = result.cards.firstWhere((c) => c.cardId == good);
    expect((first.observationId, first.revision, first.observedGeneration), (await runOf(good), 1, 1));
    expect(first.source.evidenceKeys, [for (final e in await s.q('SELECT event_key FROM events WHERE card_id=? ORDER BY ordinal', [good])) e['event_key']]);
  });

  test('SQL 出错照常抛出，不当成坏卡跳过', () async {
    await publish();
    await db.customStatement('ALTER TABLE run_outputs RENAME TO gone');
    await expectLater(convertCardPeople(s), throwsA(isA<Exception>().having((e) => '$e', '原因', contains('run_outputs'))));
  });

  test('作废、待复核的人工拆合不算；同时有几条时用最后一条', () async {
    final card = await publish(2), run = await runOf(card);
    final keys = [for (final e in await s.q('SELECT event_key FROM events WHERE card_id=? ORDER BY ordinal', [card])) e['event_key'] as String];
    final text = (await s.q('SELECT content FROM cards WHERE id=?', [card])).single['content'] as String, half = text.length ~/ 2;
    Future<void> boundary(String id, int at, {String state = 'ok', bool revoked = false, required int time}) => s.x(
            "INSERT INTO user_overrides (id, card_id, base_revision, target_kind, operation, value_json, remap_state, created_utc_ms, revoked_utc_ms) "
            "VALUES (?, ?, 1, 'segmentation', 'set', ?, ?, ?, ?)", [
          id, card,
          jsonEncode({'boundaries': [
            {'event_key': keys[0], 'anchor_start': 0, 'anchor_end': at, 'anchor_text': text.substring(0, at)},
            {'event_key': keys[1], 'anchor_start': at, 'anchor_end': text.length, 'anchor_text': text.substring(at)},
          ]}),
          state, time, revoked ? 1 : null,
        ]);
    await boundary('used', half, time: 2);
    await boundary('older', 3, time: 1);
    await boundary('revoked', 4, time: 3, revoked: true);
    await boundary('review', 5, time: 4, state: 'needs_review');
    final converted = (await convertCardPeople(s)).cards.single;
    expect(converted.source.segments, [(0, half), (half, text.length)]);
    expect(converted.observationId, run);
  });

  group('卡片状态', () {
    Future<void> job(String card, {int revision = 1, int generation = 1, String state = 'dead', String? error}) => s.x(
        'INSERT INTO processing_jobs (id, kind, subject_id, target_revision, generation, idempotency_key, state, last_error_class, created_utc_ms) '
        "VALUES (?, 'analyze_card', ?, ?, ?, ?, ?, ?, 1)",
        [s.newId(), card, revision, generation, s.newId(), state, error]);
    Future<Map<String, (int, bool, bool)>> states(Map<String, int> observed) async =>
        {for (final x in await convertPeopleStates(s, observed, nowUtcMs: s.now)) x.cardId: (x.generation, x.paused, x.capped)};

    test('暂停：只有同版本、同代际、没取消的任务因密钥或余额停下时不算用户暂停', () async {
      Future<String> paused(Future<void> Function(String card) jobs, {int generation = 1}) async {
        final card = await cardCommands(s).writeCard('小张来了。', autoAnalyze: false);
        await s.x('UPDATE cards SET analysis_generation=? WHERE id=?', [generation, card]);
        await jobs(card);
        return card;
      }

      final expected = <String, bool>{
        await paused((c) async {}): true,
        for (final e in ['auth', 'paymentRequired', 'blockedUserAgent', 'credentials']) await paused((c) => job(c, error: e)): false,
        await paused((c) => job(c, error: 'auth', state: 'waiting_dependency')): false,
        await paused((c) => job(c, error: 'auth', state: 'cancelled')): true, // 用户后来暂停，任务被取消
        await paused((c) => job(c, error: 'auth'), generation: 2): true, // 别的代际的错误
        await paused((c) => job(c, revision: 2, error: 'auth')): true, // 别的版本的错误
        await paused((c) => job(c, error: 'timeout')): true,
        await paused((c) => job(c)): true,
      };
      await s.x("INSERT OR REPLACE INTO settings (name, value_json) VALUES ('service_paused', '{}')"); // 全局标记不影响判断
      expect({for (final e in (await states({})).entries) e.key: e.value.$2}, expected);
      final running = await cardCommands(s).writeCard('小张来了。');
      await job(running, error: 'auth');
      expect((await states({}))[running], (1, false, false), reason: '不是暂停状态的卡不看任务');
      await checkSample(s, 'rules_paused');
    });

    test('代际沿用；最近 7 天里没认过的标待认，更早的等手动', () async {
      final recent = await publish(1, 7), old = await publish(1, 8), oldAgain = await publish(1, 30), oldDone = await publish(1, 30), today = await publish();
      await s.x('UPDATE cards SET analysis_generation=3 WHERE id IN (?, ?)', [oldAgain, oldDone]);
      expect(await states({oldAgain: 2, oldDone: 3}), {
        recent: (1, false, false),
        old: (1, false, true),
        oldAgain: (3, false, true), // 有旧结果、又点过重新识别：结果照样显示，但不自动认
        oldDone: (3, false, false),
        today: (1, false, false),
      });
      await s.x('UPDATE analysis_runs SET generation=3 WHERE card_id=?', [oldDone]); // 样本里让这张卡真的满足当前代际
      await checkSample(s, 'rules_generation');
    });

    test('轮次的代际比卡片大（旧表不拦）：卡片代际取大的，能写进新表', () async {
      final card = await publish(1, 30);
      await s.x('UPDATE analysis_runs SET generation=5 WHERE card_id=?', [card]);
      expect(await states({card: 5}), {card: (5, false, false)});
      await checkSample(s, 'rules_generation_larger'); // 还没写入新表
      await s.tx(() async => writeConverted(s, await convertCardPeople(s)));
      expect(await s.q('SELECT generation, observed_generation FROM card_people_state'), [{'generation': 5, 'observed_generation': 5}]);
    });

    test('写入之后：老卡不自动认，服务恢复也不认；手动或改正文后才认；最近的没认过的卡自动认', () async {
      final old = await cardCommands(s).writeCard('以前写的。', inputUtcMs: s.now - 30 * 86400000);
      final recent = await cardCommands(s).writeCard('昨天写的。', inputUtcMs: s.now - 86400000);
      await s.tx(() async => writeConverted(s, await convertCardPeople(s)));
      Future<List<Object?>> waiting() async => [
            for (final d in await s.q('SELECT DISTINCT record_date FROM cards ORDER BY record_date'))
              for (final c in await dayPeopleCards(s, d['record_date'] as String)) c['id'],
          ];
      expect(await waiting(), [recent]);
      await s.x("UPDATE card_people_state SET service_failed=1, failed_generation=generation WHERE card_id=?", [recent]);
      expect(await waiting(), isEmpty);
      await s.tx(() => clearServiceFailures(s));
      expect(await waiting(), [recent], reason: '服务恢复只放开因服务失败停下的');
      await s.tx(() => requestCardPeople(s, old, urgent: true));
      expect(await waiting(), [old, recent], reason: '手动提出新的代际后照常认');
      expect(await enqueueDayPeople(s), isPositive);
    });
  });

  test('只标多段卡（或没有事件行、分不清的卡）上针对一段的纠正，含已作废的；绑定和补人不标', () async {
    final multi = await publish(2), single = await publish(), unknown = await cardCommands(s).writeCard('没识别过。', autoAnalyze: false);
    await s.x("INSERT INTO people (id, display_name, palette_id, confirmed_utc_ms) VALUES ('a', '小张', 0, 1)");
    Future<String> override(String card, String kind, {bool revoked = false}) async {
      final id = s.newId();
      final (signature, operation, value) = switch (kind) { // 与真实写入的写法相同，样本里要能重建
        'mention' => ('alias:小张', 'set', {'role': 'participant'}),
        'mention_add' => ('person:a', 'add', {'person_id': 'a', 'role': 'mentioned'}),
        _ => ('pending:${pendingPersonKey(card, '小张', '')}', 'set', {'person_id': 'a'}),
      };
      await s.x('INSERT INTO card_person_overrides (id, card_id, base_revision, target_kind, anchor_start, anchor_end, anchor_text, anchor_before, anchor_after, '
          "target_signature, operation, value_json, created_utc_ms, revoked_utc_ms) VALUES (?, ?, 1, ?, 0, 2, '小张', '', '', ?, ?, ?, 1, ?)",
          [id, card, kind, signature, operation, jsonEncode(value), revoked ? 1 : null]);
      return id;
    }

    final marked = {await override(multi, 'mention'), await override(multi, 'mention', revoked: true), await override(unknown, 'mention')};
    for (final kind in ['person_binding', 'mention_add']) {
      await override(multi, kind);
    }
    await override(single, 'mention');
    await override(single, 'mention', revoked: true);
    expect((await convertSegmentLocal(s)).toSet(), marked);
    await checkSample(s, 'rules_segment_local');
  });

  group('关系', () {
    late String card, event;
    var n = 0;
    setUp(() async {
      n = 0;
      for (final p in ['a', 'b', 'c', 'd', 'e', 'f']) {
        await s.x("INSERT INTO people (id, display_name, palette_id, confirmed_utc_ms) VALUES (?, ?, 0, 1)", [p, '人物$p']);
      }
      card = await publish();
      event = (await s.q('SELECT event_key FROM events WHERE card_id=?', [card])).single['event_key'] as String;
    });

    /// 一条识别出的关系；默认满足全部条件。返回事实键。
    Future<String> relation(String a, String b,
        {String kind = 'friend', bool directed = false, String period = 'current', String basis = 'explicit', String state = 'active', String? on, String? signature}) async {
      final key = 'fact${++n}', at = on ?? event;
      final owner = (await s.q('SELECT card_id FROM events WHERE event_key=?', [at])).single['card_id'];
      await s.x("INSERT INTO fact_identities (fact_key, kind, card_id, signature, state, created_utc_ms) VALUES (?, 'relation', ?, ?, ?, 1)",
          [key, owner, signature ?? 'sig$n', state]);
      await s.x('INSERT INTO relations (fact_key, a_person_id, b_person_id, kind, directed, period, basis, source_event_key) VALUES (?, ?, ?, ?, ?, ?, ?, ?)',
          [key, a, b, kind, directed ? 1 : 0, period, basis, at]);
      return key;
    }

    Future<void> userRelation(String a, String b, {String kind = 'friend', bool directed = false, String period = 'current', String state = 'active', String? replaces}) =>
        s.x('INSERT INTO user_relations (relation_key, a_person_id, b_person_id, kind, directed, period, replaces_fact_key, state, created_utc_ms) '
            'VALUES (?, ?, ?, ?, ?, ?, ?, ?, 1)', [s.newId(), a, b, kind, directed ? 1 : 0, period, replaces, state]);

    Future<List<String>> converted() async =>
        [for (final r in await convertRelations(s)) '${r.a}-${r.b} ${r.kind} ${r.directed == 1 ? '有向' : '无向'} ${r.period}'];

    test('只转明说的、身份有效的；改过的、回收站里的、没有当前轮次的卡不转', () async {
      await relation('a', 'b');
      await relation('b', 'c', basis: 'inferred');
      await relation('a', 'c', state: 'retired');
      for (final change in ['revision=2', 'deleted_utc_ms=1, purge_after_utc_ms=2', 'current_run_id=NULL']) {
        final other = await publish();
        await relation('a', 'd', on: (await s.q('SELECT event_key FROM events WHERE card_id=?', [other])).single['event_key'] as String);
        await s.x('UPDATE cards SET $change WHERE id=?', [other]);
      }
      expect(await converted(), ['a-b friend 无向 current']);
      await checkSample(s, 'rules_relation_scope');
    });

    test('用户改过、删过、拒绝过的不转；这些操作作废后照常转', () async {
      final replaced = await relation('a', 'b'), restored = await relation('a', 'c');
      await userRelation('e', 'f', kind: 'family', replaces: replaced);
      await userRelation('e', 'f', kind: 'partner', replaces: restored, state: 'revoked');
      final deleted = await relation('a', 'd'), undeleted = await relation('a', 'e');
      final remapped = await relation('c', 'd'), review = await relation('c', 'e'), orphaned = await relation('c', 'f');
      for (final (fact, state, revoked) in [
        (deleted, 'ok', null), (undeleted, 'ok', 1), (remapped, 'remapped', null),
        (review, 'needs_review', null), (orphaned, 'orphaned', null), // 这两种删除现在不生效，关系还显示着
      ]) {
        await s.x("INSERT INTO user_overrides (id, card_id, base_revision, target_kind, fact_key, operation, remap_state, created_utc_ms, revoked_utc_ms) "
            "VALUES (?, ?, 1, 'relation', ?, 'delete', ?, 1, ?)", [s.newId(), card, fact, state, revoked]);
      }
      await relation('b', 'c', signature: '拒绝的');
      await relation('b', 'd', signature: '又放回的');
      await relation('b', 'e', signature: '别的种类');
      for (final (kind, key, revoked) in [('relation', '拒绝的', null), ('relation', '又放回的', 1), ('milestone', '别的种类', null)]) {
        await s.x('INSERT INTO rejection_rules (id, kind, rule_key, rejected_utc_ms, revoked_utc_ms) VALUES (?, ?, ?, 1, ?)', [s.newId(), kind, key, revoked]);
      }
      expect(await converted(), [for (final p in ['a-c', 'a-e', 'c-e', 'c-f', 'b-d', 'b-e']) '$p friend 无向 current']);
      await checkSample(s, 'rules_relation_undone');
    });

    test('两端沿合并链找到最终的人：无向的重新排序，有向的不换；同一个人、归档的人、成环的不转', () async {
      await s.x("UPDATE people SET merged_into='d' WHERE id='a'");
      await s.x("UPDATE people SET merged_into='e' WHERE id='d'"); // a → d → e
      await relation('a', 'b'); // e-b → b-e
      await relation('a', 'c', kind: 'teacher_student', directed: true); // e 是老师，不换顺序
      await relation('d', 'e'); // 合并成同一个人
      await s.x("UPDATE people SET archived_utc_ms=1 WHERE id='f'");
      await relation('b', 'f');
      expect(await converted(), ['b-e friend 无向 current', 'e-c teacher_student 有向 current']);
      await checkSample(s, 'rules_relation_merged');
      await s.x("UPDATE people SET merged_into='a' WHERE id='e'"); // 旧数据成环：只丢这几条，不报错也不死循环
      expect(await converted(), isEmpty);
    });

    test('按整组键去重：合并后重复的只转一条；已有的用户关系只挡完全相同的', () async {
      await s.x("UPDATE people SET merged_into='b' WHERE id='c'");
      await relation('a', 'b');
      await relation('a', 'c'); // 合并后与上一条相同
      await relation('a', 'b', period: 'past');
      await relation('a', 'b', kind: 'teacher_student', directed: true);
      await relation('b', 'a', kind: 'teacher_student', directed: true); // 方向相反，是另一条
      await userRelation('a', 'd');
      await userRelation('a', 'e', state: 'revoked');
      await relation('a', 'd');
      await relation('a', 'd', kind: 'teacher_student', directed: true);
      await relation('a', 'e');
      await userRelation('c', 'd', kind: 'family'); // 用户关系也按合并后的人比较
      await relation('b', 'd', kind: 'family');
      expect(await converted(), [
        'a-b friend 无向 current',
        'a-b friend 无向 past',
        'a-b teacher_student 有向 current',
        'b-a teacher_student 有向 current',
        'a-d teacher_student 有向 current',
        'a-e friend 无向 current',
      ]);
      await checkSample(s, 'rules_relation_dedupe');
    });
  });
}
