import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:drift/native.dart';
import 'package:test/test.dart';
import 'package:timezone/data/latest.dart' as tzdata;
import 'package:zizhuan_core/infra/src/ai/envelope.dart';
import 'package:zizhuan_core/cards/src/cards.dart';
import 'package:zizhuan_core/people/src/commands/people.dart';
import 'package:zizhuan_core/base/src/clock.dart';
import 'package:zizhuan_core/base/src/ids.dart';
import 'package:zizhuan_core/infra/src/db/database.dart';
import 'package:zizhuan_core/people/src/domain/generic_terms.dart';
import 'package:zizhuan_core/people/src/domain/identity.dart';
import 'package:zizhuan_core/legacy/extraction/src/pipeline/queue.dart';
import 'package:zizhuan_core/legacy/extraction/src/pipeline/runner.dart';
import 'package:zizhuan_core/infra/src/db/store.dart';
import 'package:zizhuan_core/legacy/extraction/src/pipeline/validate.dart';
import 'package:zizhuan_core/legacy/extraction/src/projection/rebuild.dart';

import '../legacy/extraction/pipeline_test.dart' show FakeExtractor;
import 'people_test.dart' show extraction, person, mention;
import 'package:zizhuan_core/infra/src/commands/command_log.dart';
import 'package:zizhuan_core/assembly/assembly.dart';
import '../support/convert_check.dart';

void main() {
  setUpAll(tzdata.initializeTimeZones);
  final schema = jsonDecode(File('../../../lab/model-contract/extract_v3.schema.json').readAsStringSync()) as Map;
  late AppDb db;
  late Store s;
  late FakeClock clock;
  late CardCommands cards;
  late PeopleCommands people;
  late FakeExtractor fx;
  late Runner runner;

  setUp(() {
    db = assembledDb(NativeDatabase.memory());
    clock = FakeClock(DateTime.utc(2026, 11, 16, 12).millisecondsSinceEpoch);
    s = assembledStore(db, clock, newId: sequentialIds('n'));
    cards = cardCommands(s);
    people = peopleCommands(s);
    fx = FakeExtractor();
    runner = Runner(s, fx, schema);
  });
  tearDown(() => db.close());
  tearDown(() => checkPeopleConversion(s)); // 第 5 步对拍；后注册的先执行，在关库之前

  Future<String> publish(String alias, {String? context}) async {
    final text = context == null ? '$alias来了。' : '$alias和$context聊天。';
    final c = await cards.writeCard(text);
    fx.script.add((_) => (error: null, raw: extraction(text,
        [person('p', alias), if (context != null) person('x', context)],
        [[mention('p'), if (context != null) mention('x')]])));
    expect(await runner.runNext(), RunResult.done);
    return c;
  }

  Future<Row> pending(String card, {String? alias}) async {
    final rows = await s.q('SELECT * FROM pending_confirmations WHERE card_id=? ORDER BY rowid', [card]);
    return alias == null ? rows.single : rows.singleWhere((r) => (jsonDecode(r['payload_json'] as String) as Map)['alias'] == alias);
  }
  Future<List<Row>> mentions(String card) => s.q('SELECT m.id,m.evidence_key AS event_key,m.person_id,m.pending_key AS pending_person_key,m.role,m.surface,m.descriptor,m.source,m.selectors FROM card_people m JOIN events e ON e.event_key=m.evidence_key WHERE e.card_id=? ORDER BY e.ordinal, m.surface', [card]);
  Future<String?> confirm(String card, PersonChoice choice, {String? alias}) async {
    final p = await pending(card, alias: alias);
    return (await people.confirmPerson(p['id'] as String, choice, generation: p['generation'] as int)).personId;
  }
  Future<void> addPerson(String id, {String? into, bool self = false}) => s.x(
      'INSERT INTO people (id, display_name, palette_id, confirmed_utc_ms, merged_into, is_self) VALUES (?, ?, 0, ?, ?, ?)', [id, id, s.now, into, self ? 1 : 0]);
  Future<String> addAlias(String id, String alias, {bool revoked = false}) async {
    final rowId = s.newId();
    await s.x("INSERT INTO person_aliases (id, person_id, alias, alias_norm, source, created_utc_ms, revoked_utc_ms) VALUES (?, ?, ?, ?, 'confirm', ?, ?)",
        [rowId, id, alias, normalizePersonText(alias), s.now, revoked ? s.now : null]);
    return rowId;
  }
  // 比较用户源数据，不把事务提交前后的 FTS 派生队列算成用户数据变化。
  Future<String> dump() async {
    final tables = await s.q("SELECT name FROM sqlite_master WHERE type='table' AND name NOT LIKE 'sqlite_%' AND name NOT GLOB 'search_index*' AND name<>'search_dirty' ORDER BY name");
    return jsonEncode({for (final t in tables) t['name'] as String: await s.q('SELECT * FROM "${t['name']}" ORDER BY rowid')});
  }
  Matcher rejected(String reason) => throwsA(isA<CommandRejected>().having((e) => e.reason, 'reason', reason));
  Future<void> unchanged(Future<Object?> Function() action, String reason) async {
    final before = await dump();
    await expectLater(action(), rejected(reason));
    expect(await dump(), before);
  }
  Future<void> reanalyze(String card, String alias) async {
    await cards.reanalyze(card);
    final text = '$alias来了。';
    fx.script.add((_) => (error: null, raw: extraction(text, [person('p', alias)], [[mention('p')]])));
    expect(await runner.runNext(), RunResult.done);
  }

  Future<void> failedReanalysis(String card) async {
    final current = (await s.q('SELECT current_run_id FROM cards WHERE id=?', [card])).single['current_run_id'];
    await cards.reanalyze(card);
    fx.fail(ProviderErrorKind.badRequest);
    expect(await runner.runNext(), RunResult.dead);
    expect((await s.q('SELECT state, generation FROM processing_jobs WHERE subject_id=? ORDER BY rowid DESC LIMIT 1', [card])).single, {'state': 'dead', 'generation': 2});
    expect((await s.q('SELECT current_run_id, analysis_generation, analysis_state FROM cards WHERE id=?', [card])).single,
        {'current_run_id': current, 'analysis_generation': 2, 'analysis_state': 'failed'});
    expect((await s.q('SELECT generation FROM analysis_runs WHERE id=?', [current])).single['generation'], 1);
  }

  test('06 §6.2 v1.5 泛称判定表', () {
    for (final alias in ['陈老师', '王阿姨', '张师傅', '李医生', '王姐', '小王', '老李', '阿杰', '妈妈', '我妈', '外婆', '我们妈妈', '咱爸', '咱们外婆', '王妈妈']) {
      expect(isGenericPersonTerm(alias), isFalse, reason: alias);
    }
    for (final alias in ['同事', '我同事', '他女朋友', '老师', '新同事', '男同学', '隔壁老师', '邻居阿姨', '大哥', '小张的妈妈', '表姐的男朋友', '我们同事', '咱们老师', '你医生', '她男朋友']) {
      expect(isGenericPersonTerm(alias), isTrue, reason: alias);
    }
    expect(isGenericPersonTerm('　陈老师　'), isFalse);
    expect(isGenericPersonTerm('我的妈妈'), isTrue, reason: '含“的”的规则优先');
  });

  test('V1 复姓称谓是具体人物，其它泛称与修饰词边界不变', () {
    for (final alias in ['欧阳老师', '司马医生', '诸葛师傅', '王老师']) {
      expect(isGenericPersonTerm(alias), isFalse, reason: alias);
    }
    for (final alias in ['老师', '我们老师', '那个医生', '小王老师', '小欧阳老师']) {
      expect(isGenericPersonTerm(alias), isTrue, reason: alias);
    }
    expect(isGenericPersonTerm('　欧阳老师　'), isFalse);
    expect(isGenericPersonTerm('欧阳的老师'), isTrue);
  });

  test('NewPerson 完整确认：人物、绑定、别名、accepted、本卡与其它卡一起解析', () async {
    final a = await publish('小王'), b = await publish('小王');
    final oldA = await pending(a), oldB = await pending(b);
    clock.advance(const Duration(seconds: 2));
    final id = await confirm(a, const NewPerson());
    expect(id, isNotNull);
    expect((await s.q('SELECT display_name, palette_id, confirmed_utc_ms, is_self FROM people')).single,
        {'display_name': '小王', 'palette_id': 0, 'confirmed_utc_ms': s.now, 'is_self': 0});
    final binding = (await s.q('SELECT * FROM card_person_overrides')).single;
    final command = (await s.q('SELECT * FROM command_log')).single;
    expect(binding, allOf(containsPair('card_id', a), containsPair('target_kind', 'person_binding'), containsPair('operation', 'set'),
        containsPair('target_signature', 'pending:${pendingPersonKey(a, '小王', '')}'), containsPair('base_revision', 1)));
    expect(jsonDecode(binding['value_json'] as String), {'person_id': id});
    expect([binding['anchor_start'], binding['anchor_end'], binding['anchor_text']], [0, 2, '小王']);
    final alias = (await s.q('SELECT * FROM person_aliases')).single;
    expect(alias, allOf(containsPair('person_id', id), containsPair('alias', '小王'), containsPair('alias_norm', '小王'),
        containsPair('scope', 'global'), containsPair('context_person_id', null), containsPair('source', 'confirm'), containsPair('origin_command_id', command['id'])));
    expect(await pending(a), allOf(containsPair('id', oldA['id']), containsPair('state', 'accepted'), containsPair('resolved_utc_ms', s.now)));
    expect(await pending(b), allOf(containsPair('id', oldB['id']), containsPair('state', 'expired'), containsPair('resolved_utc_ms', s.now)));
    expect((await mentions(a)).single, allOf(containsPair('person_id', id), containsPair('pending_person_key', null), containsPair('source', 'user')));
    expect((await mentions(b)).single, allOf(containsPair('person_id', id), containsPair('source', 'ai')));
    expect(await s.q("SELECT * FROM pending_confirmations WHERE state='open'"), isEmpty);
    expect(command, allOf(containsPair('kind', 'confirmPerson'), containsPair('card_id', a), containsPair('expected_revision', 1)));
    expect(binding['origin_command_id'], command['id']);
    expect(fx.calls, hasLength(2), reason: '确认只重建，不发模型请求');
  });

  test('NewPerson 自定义显示名仍用原写法记录别名', () async {
    final c = await publish('小王');
    final id = await confirm(c, const NewPerson(name: '王小明'));
    expect((await s.q('SELECT display_name FROM people WHERE id=?', [id])).single['display_name'], '王小明');
    expect((await s.q('SELECT alias FROM person_aliases')).single['alias'], '小王');
  });

  test('B 重识别 dead 后，A 确认全局别名仍在同一事务更新 B 的旧轮次投影', () async {
    final b = await publish('小王'), oldPending = await pending(b);
    await failedReanalysis(b);
    final a = await publish('小王');
    final id = await confirm(a, const NewPerson());
    expect((await mentions(b)).single, allOf(containsPair('person_id', id), containsPair('pending_person_key', null), containsPair('source', 'ai')));
    expect(await pending(b), allOf(containsPair('id', oldPending['id']), containsPair('state', 'expired'), containsPair('resolved_utc_ms', s.now)));
    expect((await pending(a))['state'], 'accepted');
    expect((await s.q('SELECT generation FROM analysis_runs WHERE id=(SELECT current_run_id FROM cards WHERE id=?)', [b])).single['generation'], 1);
  });

  test('B 重识别 dead 后，A 拒绝人名仍更新 B：提及消失、待确认过期', () async {
    final b = await publish('小王'), oldPending = await pending(b);
    await failedReanalysis(b);
    final a = await publish('小王');
    expect(await confirm(a, const NotAPerson()), isNull);
    expect(await mentions(b), isEmpty);
    expect(await pending(b), allOf(containsPair('id', oldPending['id']), containsPair('state', 'expired'), containsPair('resolved_utc_ms', s.now)));
    expect((await pending(a))['state'], 'rejected');
    expect((await s.q('SELECT generation FROM analysis_runs WHERE id=(SELECT current_run_id FROM cards WHERE id=?)', [b])).single['generation'], 1);
  });

  test('人物色板按非我人数循环，第 13 人回到 0', () async {
    await addPerson('self', self: true);
    for (var i = 0; i < 13; i++) {
      final c = await publish('人物$i');
      final id = await confirm(c, const NewPerson(remember: false));
      expect((await s.q('SELECT palette_id FROM people WHERE id=?', [id])).single['palette_id'], i % 12);
    }
    expect(await s.q('SELECT id FROM people WHERE is_self=0'), hasLength(13));
    expect(await s.q('SELECT * FROM person_aliases'), isEmpty);
  });

  test('ExistingPerson 沿合并链绑定；remember=false 不改其它卡片', () async {
    await addPerson('C');
    await addPerson('B', into: 'C');
    await addPerson('A', into: 'B');
    final a = await publish('小王'), b = await publish('小王');
    final beforeB = [await pending(b), await mentions(b)];
    expect(await confirm(a, const ExistingPerson('A', remember: false)), 'C');
    expect((await mentions(a)).single['person_id'], 'C');
    expect([await pending(b), await mentions(b)], beforeB, reason: 'mentions.id 不变证明另一张卡没有重建');
    expect(await s.q('SELECT * FROM person_aliases'), isEmpty);
    expect(await s.q('SELECT id FROM people'), hasLength(3));
  });

  test('NewPerson remember=false 仍写绑定，不传播到其它卡', () async {
    final a = await publish('小王'), b = await publish('小王');
    final beforeB = await mentions(b);
    final id = await confirm(a, const NewPerson(remember: false));
    expect((await mentions(a)).single['person_id'], id);
    expect(await s.q('SELECT * FROM card_person_overrides'), hasLength(1));
    expect(await s.q('SELECT * FROM person_aliases'), isEmpty);
    expect(await mentions(b), beforeB);
    expect((await pending(b))['state'], 'open');
  });

  test('泛称无 context 不写 global，仅通过本卡绑定解析', () async {
    await addPerson('P');
    final a = await publish('老师'), b = await publish('老师');
    expect(await confirm(a, const ExistingPerson('P')), 'P');
    expect(await s.q('SELECT * FROM person_aliases'), isEmpty);
    expect((await mentions(a)).single['person_id'], 'P');
    expect((await pending(b))['state'], 'open');
    expect((await mentions(b)).single['person_id'], isNull);
  });

  test('泛称 with_context：满足上下文的另一卡解析，不满足的卡仍待确认', () async {
    await addPerson('X');
    await addAlias('X', '小张');
    final a = await publish('老师', context: '小张'), b = await publish('老师', context: '小张'), alone = await publish('老师');
    final id = await confirm(a, const NewPerson(contextPersonId: 'X'));
    final alias = (await s.q("SELECT * FROM person_aliases WHERE alias_norm='老师'")).single;
    expect(alias, allOf(containsPair('scope', 'with_context'), containsPair('context_person_id', 'X'), containsPair('person_id', id)));
    expect((await pending(b))['state'], 'expired');
    expect((await mentions(b)).singleWhere((m) => m['surface'] == '老师')['person_id'], id);
    expect((await pending(alone))['state'], 'open');
    expect((await mentions(alone)).single['person_id'], isNull);
  });

  test('显式 context 按参数规则优先于 remember=false，并归一到合并链末端', () async {
    await addPerson('X');
    await addPerson('oldX', into: 'X');
    await addPerson('P');
    final a = await publish('老师');
    await confirm(a, const ExistingPerson('P', remember: false, contextPersonId: 'oldX'));
    expect((await s.q('SELECT scope, context_person_id FROM person_aliases')).single, {'scope': 'with_context', 'context_person_id': 'X'});
  });

  test('姓加称谓和我妈可以记住为 global 别名', () async {
    for (final name in ['陈老师', '王阿姨', '张师傅', '李医生', '我妈']) {
      final c = await publish(name);
      final id = await confirm(c, const NewPerson());
      expect((await s.q('SELECT scope FROM person_aliases WHERE person_id=?', [id])).single['scope'], 'global');
    }
  });

  test('NotAPerson：规则、mention delete、rejected、跨卡消失，重识别不再问', () async {
    final a = await publish('小王'), b = await publish('小王');
    final p = await pending(a);
    expect(await confirm(a, const NotAPerson()), isNull);
    final rule = (await s.q('SELECT * FROM rejection_rules')).single;
    expect(rule, allOf(containsPair('kind', 'not_a_person'), containsPair('rule_key', '小王'), containsPair('expires_utc_ms', null), containsPair('revoked_utc_ms', null)));
    final deletion = (await s.q('SELECT * FROM card_person_overrides')).single;
    expect(deletion, allOf(containsPair('target_kind', 'mention'), containsPair('operation', 'delete'),
        containsPair('target_signature', 'alias:小王'), containsPair('value_json', null)));
    expect(deletion['event_key'], isNotNull);
    expect((await pending(a))['state'], 'rejected');
    expect((await pending(b))['state'], 'expired');
    expect(await mentions(a), isEmpty);
    expect(await mentions(b), isEmpty);
    final closed = await pending(a);
    clock.advance(const Duration(seconds: 3));
    await reanalyze(a, '小王');
    expect(await mentions(a), isEmpty);
    expect(await pending(a), closed);
    expect((await pending(a))['id'], p['id']);
    expect(await s.q("SELECT id FROM pending_confirmations WHERE state='open'"), isEmpty);
    expect(await s.q('SELECT * FROM people'), isEmpty);
  });

  test('NotAPerson 按 alias 给每个相关事件写 delete，不受不同说明影响', () async {
    const text = '小王来了。小王走了。';
    final c = await cards.writeCard(text);
    fx.script.add((_) => (error: null, raw: extraction(text, [person('a', '小王', '同事'), person('b', '小王', '同学')], [[mention('a')], [mention('b')]])));
    expect(await runner.runNext(), RunResult.done);
    final rows = await s.q('SELECT * FROM pending_confirmations WHERE card_id=? ORDER BY rowid', [c]);
    await people.confirmPerson(rows.last['id'] as String, const NotAPerson(), generation: 1);
    final deletions = await s.q('SELECT * FROM card_person_overrides ORDER BY anchor_start');
    expect(deletions.map((o) => [o['anchor_start'], o['anchor_end']]), [[0, 2], [5, 7]]);
    expect(deletions.map((o) => o['target_signature']).toSet(), {'alias:小王'});
    expect(deletions.map((o) => o['remap_state']).toSet(), {'ok'});
    expect(await s.q('SELECT e.ordinal FROM events e JOIN card_person_overrides o ON o.event_key=e.event_key ORDER BY e.ordinal'), [{'ordinal': 0}, {'ordinal': 1}]);
  });

  test('已有活动别名不重复写，也不重建其它卡片', () async {
    await addPerson('P');
    await addPerson('Q');
    await addAlias('P', '小王');
    await addAlias('Q', '小王');
    final a = await publish('小王'), b = await publish('小王');
    final aliases = await s.q('SELECT * FROM person_aliases ORDER BY id'), beforeB = await mentions(b);
    expect((await pending(a))['kind'], 'person_choice');
    await confirm(a, const ExistingPerson('P'));
    expect(await s.q('SELECT * FROM person_aliases ORDER BY id'), aliases);
    expect(await mentions(b), beforeB);
    expect((await pending(b))['state'], 'open');
  });

  test('已作废同键别名保留不动，再记住新建行并传播到其它卡片', () async {
    await addPerson('P');
    final id = await addAlias('P', '小王', revoked: true);
    final old = await s.q('SELECT * FROM person_aliases WHERE id=?', [id]);
    final a = await publish('小王'), b = await publish('小王');
    await confirm(a, const ExistingPerson('P'));
    final alias = (await s.q('SELECT * FROM person_aliases WHERE revoked_utc_ms IS NULL')).single;
    expect(alias['id'], isNot(id));
    expect(await s.q('SELECT * FROM person_aliases WHERE id=?', [id]), old);
    expect(await s.q('SELECT id FROM person_aliases'), hasLength(2));
    expect(alias['revoked_utc_ms'], isNull);
    expect((await mentions(b)).single['person_id'], 'P');
    expect((await pending(b))['state'], 'expired');
  });

  test('已有活动拒绝规则不重复写', () async {
    final c = await publish('小王');
    await s.x("INSERT INTO rejection_rules (id, kind, rule_key, rejected_utc_ms) VALUES ('r', 'not_a_person', '小王', ?)", [s.now]);
    final before = await s.q('SELECT * FROM rejection_rules');
    await confirm(c, const NotAPerson());
    expect(await s.q('SELECT * FROM rejection_rules'), before);
    expect(await mentions(c), isEmpty);
  });

  test('已作废同键拒绝规则保留不动，再拒绝新建行并传播', () async {
    await s.x("INSERT INTO rejection_rules (id, kind, rule_key, rejected_utc_ms, revoked_utc_ms) VALUES ('r', 'not_a_person', '小王', 1, 2)");
    final old = await s.q("SELECT * FROM rejection_rules WHERE id='r'");
    final a = await publish('小王'), b = await publish('小王');
    await confirm(a, const NotAPerson());
    final rule = (await s.q('SELECT * FROM rejection_rules WHERE revoked_utc_ms IS NULL')).single;
    expect(rule['id'], isNot('r'));
    expect([rule['revoked_utc_ms'], rule['rejected_utc_ms']], [null, s.now]);
    expect(await s.q("SELECT * FROM rejection_rules WHERE id='r'"), old);
    expect(await s.q('SELECT id FROM rejection_rules'), hasLength(2));
    expect(await mentions(b), isEmpty);
    expect((await pending(b))['state'], 'expired');
  });

  test('写入新别名后其它卡若多命中，则更新为 person_choice', () async {
    final a = await publish('小王'), b = await publish('小王');
    final beforeB = await pending(b);
    await addPerson('P');
    await addAlias('P', '小王'); // 模拟尚未重建的旧 open
    final id = await confirm(a, const NewPerson());
    final afterB = await pending(b), payload = jsonDecode(afterB['payload_json'] as String) as Map;
    expect([afterB['id'], afterB['state'], afterB['kind']], [beforeB['id'], 'open', 'person_choice']);
    expect((payload['candidates'] as List).map((p) => (p as Map)['person_id']).toSet(), {'P', id});
    expect((await mentions(b)).single['person_id'], isNull);
  });

  test('传播仅重建同 alias 的 open 人物待确认所在未删除卡片', () async {
    final a = await publish('小王'), otherAlias = await publish('小李'), closed = await publish('小王'), deleted = await publish('小王');
    final closedPending = await pending(closed);
    await s.x("UPDATE pending_confirmations SET state='dismissed', resolved_utc_ms=? WHERE id=?", [s.now, closedPending['id']]);
    // 保留一个 open，单独验证传播查询排除 deleted 卡片。
    await s.x('UPDATE cards SET deleted_utc_ms=?, purge_after_utc_ms=? WHERE id=?', [s.now, s.now + 1000, deleted]);
    final before = [await pending(otherAlias), await mentions(otherAlias), await pending(closed), await mentions(closed), await pending(deleted), await mentions(deleted)];
    await confirm(a, const NewPerson());
    expect([await pending(otherAlias), await mentions(otherAlias), await pending(closed), await mentions(closed), await pending(deleted), await mentions(deleted)], before);
  });

  test('无关卡片的 open payload 是坏 JSON 时，确认及同写法传播照常成功', () async {
    final a = await publish('小王'), b = await publish('小王'), unrelated = await publish('小李');
    final bad = await pending(unrelated);
    await s.x('UPDATE pending_confirmations SET payload_json=? WHERE id=?', ['{bad JSON', bad['id']]);
    final before = [await pending(unrelated), await mentions(unrelated)];
    final id = await confirm(a, const NewPerson());
    expect((await mentions(a)).single['person_id'], id);
    expect((await mentions(b)).single['person_id'], id);
    expect((await pending(b))['state'], 'expired');
    expect([await pending(unrelated), await mentions(unrelated)], before);
  });

  test('跨卡重建失败，人物/绑定/别名/accepted 及所有投影整笔回滚', () async {
    final a = await publish('小王'), b = await publish('小王');
    await db.customStatement('''
      CREATE TRIGGER fail_related BEFORE INSERT ON card_people
      WHEN NEW.evidence_key IN (SELECT event_key FROM events WHERE card_id='$b')
      BEGIN SELECT RAISE(ABORT, 'cross-card rebuild failed'); END
    ''');
    expectedRebuildFailure = 'cross-card rebuild failed';
    final before = await dump();
    await expectLater(confirm(a, const NewPerson()), throwsA(allOf(
      isNot(isA<CommandRejected>()),
      isA<SqliteException>().having((e) => e.message, 'message', contains('cross-card rebuild failed')),
    )));
    expect(await dump(), before);
  });

  test('确认时重建抛出的数据错误原样传播，事务整笔回滚', () async {
    await addPerson('A');
    await addPerson('B', into: 'A');
    await addAlias('A', '小李');
    const text = '小王和小李聊天。';
    final c = await cards.writeCard(text);
    fx.script.add((_) => (error: null, raw: extraction(text, [person('a', '小王'), person('b', '小李')], [[mention('a'), mention('b')]])));
    expect(await runner.runNext(), RunResult.done);
    await s.x("UPDATE people SET merged_into='B' WHERE id='A'");
    expectedRebuildFailure = '人物合并链存在环';
    final before = await dump();
    await expectLater(confirm(c, const NewPerson(remember: false)), throwsA(allOf(
      isNot(isA<CommandRejected>()),
      isA<StateError>().having((e) => e.message, 'message', contains('人物合并链存在环')),
    )));
    expect(await dump(), before);
  });

  test('不存在的待确认 → stale，数据库完全不变', () async {
    await unchanged(() => people.confirmPerson('absent', const NewPerson(), generation: 1), 'stale');
  });

  test('调用方 generation 不符 → stale，不提交任何改动', () async {
    final c = await publish('小王'), p = await pending(c);
    await unchanged(() => people.confirmPerson(p['id'] as String, const NewPerson(), generation: 2), 'stale');
  });

  test('调用方 generation 不符优先，卡片也已编辑时仍不更新行', () async {
    final c = await publish('小王'), p = await pending(c);
    await cards.editCard(c, '小王走了。', expectedRevision: 1);
    await unchanged(() => people.confirmPerson(p['id'] as String, const NewPerson(), generation: 2), 'stale');
  });

  test('编辑后确认旧行：expired 与 resolved 已提交，然后抛 stale', () async {
    final c = await publish('小王'), p = await pending(c);
    await cards.editCard(c, '小王走了。', expectedRevision: 1);
    clock.advance(const Duration(seconds: 5));
    await expectLater(people.confirmPerson(p['id'] as String, const NewPerson(), generation: 1), rejected('stale'));
    expect(await pending(c), allOf(containsPair('id', p['id']), containsPair('state', 'expired'), containsPair('resolved_utc_ms', s.now)));
    expect(await s.q('SELECT * FROM people'), isEmpty);
    expect(await s.q('SELECT * FROM card_person_overrides'), isEmpty);
    expect(await s.q('SELECT * FROM person_aliases'), isEmpty);
  });

  test('旧 open 与当前已发布版本不符：提交过期处理和重建结果，再抛 stale', () async {
    final c = await publish('小王'), p = await pending(c);
    await s.x('UPDATE pending_confirmations SET card_revision=0 WHERE id=?', [p['id']]);
    await addPerson('P');
    await addAlias('P', '小王');
    clock.advance(const Duration(seconds: 5));
    await expectLater(people.confirmPerson(p['id'] as String, const NewPerson(), generation: 1), rejected('stale'));
    expect((await pending(c))['state'], 'expired');
    expect((await pending(c))['resolved_utc_ms'], s.now);
    expect((await mentions(c)).single['person_id'], 'P', reason: '重建的投影和 expired 在拒绝前已经一起提交');
    expect(await s.q('SELECT * FROM card_person_overrides'), isEmpty);
    expect(await s.q('SELECT id FROM people'), [{'id': 'P'}]);
  });

  test('重识别 queued 时旧确认 stale：同一行以 gen2 重开，再确认成功，新轮次保留绑定', () async {
    final c = await publish('小王'), p = await pending(c);
    await cards.reanalyze(c);
    expect((await s.q('SELECT state FROM processing_jobs WHERE subject_id=? ORDER BY rowid DESC LIMIT 1', [c])).single['state'], 'queued');
    await expectLater(people.confirmPerson(p['id'] as String, const NewPerson(), generation: 1), rejected('stale'));
    final reopened = await pending(c);
    expect([reopened['id'], reopened['state'], reopened['generation'], reopened['resolved_utc_ms']], [p['id'], 'open', 2, null]);
    expect(reopened['created_utc_ms'], p['created_utc_ms']);
    expect(jsonDecode(reopened['payload_json'] as String), {...(jsonDecode(p['payload_json'] as String) as Map), 'generation': 2});
    expect(await s.q('SELECT * FROM people'), isEmpty);
    expect(await s.q('SELECT * FROM card_person_overrides'), isEmpty);
    final id = (await people.confirmPerson(p['id'] as String, const NewPerson(remember: false), generation: 2)).personId;
    expect((await mentions(c)).single['person_id'], id);
    final accepted = await pending(c);
    expect(accepted['state'], 'accepted');
    fx.script.add((_) => (error: null, raw: extraction('小王来了。', [person('p', '小王')], [[mention('p')]])));
    expect(await runner.runNext(), RunResult.done);
    expect((await mentions(c)).single['person_id'], id);
    expect(await pending(c), accepted);
    expect(await s.q("SELECT * FROM pending_confirmations WHERE card_id=? AND state='open'", [c]), isEmpty);
    expect((await s.q('SELECT generation FROM analysis_runs WHERE id=(SELECT current_run_id FROM cards WHERE id=?)', [c])).single['generation'], 2);
  });

  test('同连接交错：确认先提交，已在途的新轮次随后发布仍按 pending key 绑定', () async {
    final c = await publish('小王');
    await cards.reanalyze(c);
    await s.tx(() => rebuildProjection(s, c)); // 按当前卡片代际恢复可确认的行
    final p = await pending(c), order = <String>[];
    expect(p['generation'], 2);
    final reply = Completer<void>(), confirmationWritten = Completer<void>(), allowCommit = Completer<void>();
    fx.script.add((_) async {
      await reply.future;
      return (error: null, raw: extraction('小王来了。', [person('p', '小王')], [[mention('p')]]));
    });
    final called = fx.nextCall;
    final publishing = runner.runNext().then((result) { order.add('publish'); return result; });
    await called;
    // 测试外层事务只作提交屏障；此时模型请求在另一执行路径等待，确认事务不等模型。
    final confirming = s.tx(() async {
      final id = (await people.confirmPerson(p['id'] as String, const NewPerson(remember: false), generation: 2)).personId;
      confirmationWritten.complete();
      await allowCommit.future;
      return id;
    }).then((id) { order.add('confirm'); return id; });
    await confirmationWritten.future;
    reply.complete(); // 两条执行路径同时在途，新轮次的数据库操作排在确认事务之后
    await pumpEventQueue();
    allowCommit.complete();
    final id = await confirming;
    expect(await publishing, RunResult.done);
    expect(order, ['confirm', 'publish']);
    expect((await mentions(c)).single['person_id'], id);
    expect((await pending(c))['state'], 'accepted');
    expect(await s.q('SELECT target_signature FROM card_person_overrides'), [{'target_signature': 'pending:${pendingPersonKey(c, '小王', '')}'}]);
    expect(await s.q('SELECT * FROM person_aliases'), isEmpty, reason: '发布后的绑定只来自本卡覆盖');
    expect((await s.q('SELECT generation FROM analysis_runs WHERE id=(SELECT current_run_id FROM cards WHERE id=?)', [c])).single['generation'], 2);
  });

  test('同连接交错：新轮次先提交，旧 generation 确认 stale 且不误改新待确认', () async {
    final c = await publish('小王'), old = await pending(c);
    await cards.reanalyze(c);
    final queue = JobQueue(s), job = (await queue.claim())!;
    final prepared = prepareExtraction('小王来了。', extraction('小王来了。', [person('p', '小王')], [[mention('p')]]), schema);
    expect(prepared.fatal, isEmpty);
    expect(await queue.checkpoint(job, 'extract', prepared.payload), isTrue);
    final publicationWritten = Completer<void>(), allowCommit = Completer<void>(), order = <String>[];
    late Row afterPublish;
    late String databaseAfterPublish;
    // 已有 extract 检查点，屏障内只执行数据库/纯代码，不等待任何模型请求。
    final publishing = s.tx(() async {
      expect(await runner.run(job), RunResult.done);
      afterPublish = await pending(c);
      databaseAfterPublish = await dump();
      publicationWritten.complete();
      await allowCommit.future;
    }).then((_) { order.add('publish'); });
    await publicationWritten.future;
    final confirming = expectLater(people.confirmPerson(old['id'] as String, const NewPerson(), generation: 1), rejected('stale'))
        .then((_) { order.add('stale'); });
    await pumpEventQueue();
    allowCommit.complete();
    await Future.wait([publishing, confirming]);
    expect(order, ['publish', 'stale']);
    expect([afterPublish['id'], afterPublish['generation'], afterPublish['state']], [old['id'], 2, 'open']);
    expect(await pending(c), afterPublish, reason: 'payload、状态、resolved、created 等整行保持发布后的值');
    expect(await dump(), databaseAfterPublish);
    expect(fx.calls, hasLength(1), reason: '新轮次从检查点发布，没有再调用抽取服务');
  });

  for (final state in ['accepted', 'rejected', 'dismissed', 'expired']) {
    test('行已 $state 再确认 → stale，数据库完全不变', () async {
      final c = await publish('小王'), p = await pending(c);
      await s.x('UPDATE pending_confirmations SET state=?, resolved_utc_ms=? WHERE id=?', [state, s.now, p['id']]);
      await unchanged(() => confirm(c, const NewPerson()), 'stale');
    });
  }

  test('卡片已删除但行仍 open → stale，不写数据', () async {
    final c = await publish('小王');
    await s.x('UPDATE cards SET deleted_utc_ms=?, purge_after_utc_ms=? WHERE id=?', [s.now, s.now + 1000, c]);
    await unchanged(() => confirm(c, const NewPerson()), 'stale');
  });

  test('ExistingPerson 不存在 → no_person，数据库完全不变', () async {
    final c = await publish('小王');
    await unchanged(() => confirm(c, const ExistingPerson('absent')), 'no_person');
  });

  for (final choice in [const NewPerson(contextPersonId: 'absent'), const ExistingPerson('P', contextPersonId: 'absent')]) {
    test('${choice.runtimeType} 的上下文人物不存在 → no_person，不新建人物或绑定', () async {
      await addPerson('P');
      final c = await publish('老师');
      await unchanged(() => confirm(c, choice), 'no_person');
    });
  }

  test('人物合并链成环不能选定最终人物 → no_person，库不变', () async {
    await addPerson('A');
    await addPerson('B', into: 'A');
    await s.x("UPDATE people SET merged_into='B' WHERE id='A'");
    final c = await publish('小王');
    await unchanged(() => confirm(c, const ExistingPerson('A')), 'no_person');
  });

  test('空和全空白显示名 → invalid_name，库不变', () async {
    final c = await publish('小王');
    for (final name in ['', '  ', '\t　']) {
      await unchanged(() => confirm(c, NewPerson(name: name)), 'invalid_name');
    }
  });

  test('确认后重识别：本卡 binding 保留，accepted 行逐字段不变', () async {
    final c = await publish('小王');
    final id = await confirm(c, const NewPerson(remember: false)), before = await pending(c);
    clock.advance(const Duration(seconds: 5));
    await reanalyze(c, '小王');
    expect((await mentions(c)).single['person_id'], id);
    expect(await pending(c), before);
    expect(await s.q("SELECT * FROM pending_confirmations WHERE state='open'"), isEmpty);
  });

  test('确认写入的锚点可随编辑重映射，之后仍绑定同一人', () async {
    final c = await publish('小王');
    final id = await confirm(c, const NewPerson(remember: false));
    await cards.editCard(c, '今天小王来了。', expectedRevision: 1);
    fx.script.add((_) => (error: null, raw: extraction('今天小王来了。', [person('p', '小王')], [[mention('p')]])));
    expect(await runner.runNext(), RunResult.done);
    expect((await mentions(c)).single['person_id'], id);
    final binding = (await s.q('SELECT * FROM card_person_overrides')).single;
    expect([binding['anchor_start'], binding['anchor_end'], binding['remap_state']], [2, 4, 'remapped']);
    expect((await pending(c))['state'], 'accepted');
  });
}
