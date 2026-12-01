import 'dart:convert';
import 'dart:io';

import 'package:drift/native.dart';
import 'package:test/test.dart';
import 'package:timezone/data/latest.dart' as tzdata;
import 'package:zizhuan_core/cards/src/cards.dart';
import 'package:zizhuan_core/infra/src/commands/command_log.dart';
import 'package:zizhuan_core/people/src/commands/people.dart';
import 'package:zizhuan_core/legacy/extraction/src/corrections/undo.dart';
import 'package:zizhuan_core/base/src/clock.dart';
import 'package:zizhuan_core/base/src/ids.dart';
import 'package:zizhuan_core/infra/src/db/database.dart';
import 'package:zizhuan_core/legacy/extraction/src/pipeline/runner.dart';
import 'package:zizhuan_core/infra/src/db/store.dart';

import '../../people/people_test.dart' show extraction, person, mention;
import 'pipeline_test.dart' show FakeExtractor;
import 'package:zizhuan_core/assembly/assembly.dart';
import '../../support/convert_check.dart';

void main() {
  setUpAll(tzdata.initializeTimeZones);
  final schema = jsonDecode(File('../../../lab/model-contract/extract_v3.schema.json').readAsStringSync()) as Map;
  late AppDb db;
  late Store s;
  late FakeClock clock;
  late CardCommands cards;
  late PeopleCommands people;
  late UndoCommands undo;
  late FakeExtractor fx;
  late Runner runner;

  setUp(() {
    db = assembledDb(NativeDatabase.memory());
    clock = FakeClock(DateTime.utc(2026, 11, 16, 12).millisecondsSinceEpoch);
    s = assembledStore(db, clock, newId: sequentialIds('n'));
    cards = cardCommands(s);
    people = peopleCommands(s);
    undo = UndoCommands(s);
    fx = FakeExtractor();
    runner = Runner(s, fx, schema);
  });
  tearDown(() => db.close());
  tearDown(() => checkPeopleConversion(s)); // 第 5 步对拍；后注册的先执行，在关库之前

  Future<String> publish(String alias) async {
    final c = await cards.writeCard('$alias来了。');
    fx.script.add((_) => (error: null, raw: extraction('$alias来了。', [person('p', alias)], [[mention('p')]])));
    expect(await runner.runNext(), RunResult.done);
    return c;
  }
  Future<Row> pending(String c) async => (await s.q('SELECT * FROM pending_confirmations WHERE card_id=?', [c])).single;
  Future<List<Row>> mentions(String c) => s.q('SELECT m.id,m.evidence_key AS event_key,m.person_id,m.pending_key AS pending_person_key,m.role,m.surface,m.descriptor,m.source,m.selectors FROM card_people m JOIN events e ON e.event_key=m.evidence_key WHERE e.card_id=?', [c]);
  Future<({String? personId, String commandId})> confirm(String c, PersonChoice choice) async {
    final p = await pending(c);
    return people.confirmPerson(p['id'] as String, choice, generation: p['generation'] as int);
  }
  Future<void> addPerson(String id) => s.x('INSERT INTO people (id, display_name, palette_id, confirmed_utc_ms) VALUES (?, ?, 0, ?)', [id, id, s.now]);
  Future<Map> args(String id) async => jsonDecode((await s.q('SELECT args_json FROM command_log WHERE id=?', [id])).single['args_json'] as String) as Map;
  Future<String> dump() async {
    final tables = await s.q("SELECT name FROM sqlite_master WHERE type='table' AND name NOT LIKE 'sqlite_%' AND name NOT GLOB 'search_index*' AND name<>'search_dirty' ORDER BY name");
    return jsonEncode({for (final t in tables) t['name'] as String: await s.q('SELECT * FROM "${t['name']}" ORDER BY rowid')});
  }
  Matcher rejected(String reason) => throwsA(isA<CommandRejected>().having((e) => e.reason, 'reason', reason));
  Future<void> assertRevoked(String table, String origin, String undoId) async {
    final rows = await s.q('SELECT * FROM $table WHERE origin_command_id=?', [origin]);
    expect(rows, isNotEmpty);
    for (final row in rows) {
      expect(row['revoked_by_command_id'], undoId);
      if (table == 'user_relations') {
        expect(row['state'], 'revoked');
      } else {
        expect(row['revoked_utc_ms'], s.now);
      }
    }
  }
  Future<void> assertReopened(String c, Object? id) async {
    final p = await pending(c);
    expect([p['id'], p['state'], p['resolved_utc_ms']], [id, 'open', null]);
    expect((await mentions(c)).single['pending_person_key'], (jsonDecode(p['payload_json'] as String) as Map)['pending_person_key']);
    expect((await mentions(c)).single['person_id'], isNull);
  }

  for (final choice in [const NewPerson(), const ExistingPerson('P'), const NotAPerson()]) {
    test('${choice.runtimeType} 写命令日志，返回 commandId，新建人工行均带来源', () async {
      await addPerson('P');
      final c = await publish('小王'), p = await pending(c);
      final result = await confirm(c, choice);
      final command = (await s.q('SELECT * FROM command_log')).single;
      expect(command, allOf(containsPair('id', result.commandId), containsPair('kind', 'confirmPerson'), containsPair('card_id', c),
          containsPair('expected_revision', 1), containsPair('created_utc_ms', s.now), containsPair('undone_utc_ms', null)));
      final a = await args(result.commandId);
      expect(a['pendingId'], p['id']);
      expect(a['handledPendingIds'], [p['id']]);
      expect(a['newPersonId'], choice is NewPerson ? result.personId : null);
      expect((a['choice'] as Map)['kind'], choice is NewPerson ? 'newPerson' : choice is ExistingPerson ? 'existingPerson' : 'notAPerson');
      for (final table in ['card_person_overrides', if (choice is NotAPerson) 'rejection_rules' else 'person_aliases']) {
        expect((await s.q('SELECT origin_command_id FROM $table')).single['origin_command_id'], result.commandId);
      }
      expect(result.personId, choice is NotAPerson ? isNull : isNotNull);
    });
  }

  test('撤销不记别名的新人物：历史 JSON 绑定仍引用人物，归档并重开同一待确认', () async {
    final c = await publish('小王'), p = await pending(c);
    final result = await confirm(c, const NewPerson(remember: false));
    clock.advance(const Duration(seconds: 2));
    final undoId = await undo.undo(result.commandId);
    expect((await s.q('SELECT archived_utc_ms FROM people WHERE id=?', [result.personId])).single['archived_utc_ms'], s.now);
    expect((jsonDecode((await s.q('SELECT value_json FROM card_person_overrides WHERE origin_command_id=?', [result.commandId])).single['value_json'] as String) as Map)['person_id'], result.personId);
    await assertRevoked('card_person_overrides', result.commandId, undoId);
    await assertReopened(c, p['id']);
    expect((await s.q('SELECT undone_utc_ms, undone_by_command_id FROM command_log WHERE id=?', [result.commandId])).single,
        {'undone_utc_ms': s.now, 'undone_by_command_id': undoId});
    expect((await s.q('SELECT kind, card_id FROM command_log WHERE id=?', [undoId])).single, {'kind': 'undo', 'card_id': c});
    expect((await args(undoId))['commandIds'], [result.commandId]);
  });

  test('真正没有 JSON 或外键引用的新人物可在撤销时物理删除', () async {
    final c = await publish('小王');
    const personId = 'unreferenced';
    // 构造新建人物后尚未产生任何绑定/别名的命令状态，区别于有历史 JSON 绑定的正常确认。
    final commandId = await s.tx(() async {
      final id = await CommandJournal(s).record('confirmPerson', cardId: c, expectedRevision: 1,
          args: {'newPersonId': personId, 'handledPendingIds': []});
      await addPerson(personId);
      return id;
    });
    await undo.undo(commandId);
    expect(await s.q('SELECT id FROM people WHERE id=?', [personId]), isEmpty);
    expect((await s.q('SELECT undone_utc_ms FROM command_log WHERE id=?', [commandId])).single['undone_utc_ms'], s.now);
  });

  for (final revoked in [false, true]) {
    test('其它命令的${revoked ? '已作废历史' : '活动'} JSON 引用使人物保持原样，不归档', () async {
      final c = await publish('小王');
      final original = await confirm(c, const NewPerson(remember: false));
      final otherCard = await publish('小李');
      final journal = CommandJournal(s);
      final other = await s.tx(() async {
        final id = await journal.record('overrideMention', cardId: otherCard, expectedRevision: 1);
        await journal.insertOwned('card_person_overrides', id, {
          'id': 'other', 'card_id': otherCard, 'base_revision': 1, 'target_kind': 'mention', 'target_signature': 'person:${original.personId}',
          'anchor_start': 0, 'anchor_end': 2, 'anchor_text': '小李', 'anchor_before': '', 'anchor_after': '',
          'operation': 'set', 'value_json': jsonEncode({'person_id': original.personId}), 'created_utc_ms': s.now,
        });
        if (revoked) {
          final revoke = await journal.record('resetOverride', cardId: otherCard, expectedRevision: 1);
          await journal.revoke('card_person_overrides', 'other', revoke);
        }
        return id;
      });
      final beforePerson = await s.q('SELECT * FROM people WHERE id=?', [original.personId]);
      final beforeOther = await s.q('SELECT * FROM card_person_overrides WHERE origin_command_id=?', [other]);
      await undo.undo(original.commandId);
      expect(await s.q('SELECT * FROM people WHERE id=?', [original.personId]), beforePerson);
      expect(await s.q('SELECT * FROM card_person_overrides WHERE origin_command_id=?', [other]), beforeOther);
    });
  }

  test('撤销记住别名的新人物：绑定与别名作废，本卡与连带过期卡重开', () async {
    final a = await publish('小王'), b = await publish('小王');
    final pa = await pending(a), pb = await pending(b);
    final result = await confirm(a, const NewPerson());
    expect((await pending(b))['state'], 'expired');
    final undoId = await undo.undo(result.commandId);
    await assertRevoked('card_person_overrides', result.commandId, undoId);
    await assertRevoked('person_aliases', result.commandId, undoId);
    await assertReopened(a, pa['id']);
    await assertReopened(b, pb['id']);
    expect((await s.q('SELECT archived_utc_ms FROM people WHERE id=?', [result.personId])).single['archived_utc_ms'], s.now,
        reason: '只被本命令作废的历史行引用，归档并保留人物身份');
    expect(fx.calls, hasLength(2));
  });

  test('后来另一命令为新人物增加别名或关系，撤销原确认仍保持人物原样', () async {
    final a = await publish('小王');
    final first = await confirm(a, const NewPerson());
    await addPerson('Q');
    final log = CommandJournal(s), laterId = await s.tx(() => log.record('editRelation'));
    await log.insertOwned('person_aliases', laterId, {'id': 'laterAlias', 'person_id': first.personId, 'alias': '张哥', 'alias_norm': '张哥', 'source': 'user', 'created_utc_ms': s.now});
    await log.insertOwned('user_relations', laterId, {'relation_key': 'laterRelation', 'a_person_id': first.personId, 'b_person_id': 'Q', 'kind': 'friend', 'directed': 1, 'state': 'active', 'created_utc_ms': s.now});
    final before = await s.q('SELECT * FROM people WHERE id=?', [first.personId]);
    await undo.undo(first.commandId);
    expect(await s.q('SELECT * FROM people WHERE id=?', [first.personId]), before);
    expect((await s.q("SELECT revoked_utc_ms FROM person_aliases WHERE id='laterAlias'")).single['revoked_utc_ms'], isNull);
    expect((await s.q("SELECT state FROM user_relations WHERE relation_key='laterRelation'")).single['state'], 'active');
  });

  test('撤销只重建同写法，忽略无关坏 payload 与已删除卡片，已处理行不重新打开', () async {
    await addPerson('P');
    final a = await publish('小王'), dismissed = await publish('小王'), deleted = await publish('小王'), unrelated = await publish('小李');
    await s.x("UPDATE pending_confirmations SET state='dismissed', resolved_utc_ms=? WHERE card_id=?", [s.now, dismissed]);
    await cards.deleteCard(deleted);
    await s.x("UPDATE pending_confirmations SET payload_json='{broken' WHERE card_id=?", [unrelated]);
    final result = await confirm(a, const ExistingPerson('P'));
    final before = [await pending(deleted), await mentions(deleted), await pending(unrelated), await mentions(unrelated), await pending(dismissed)];
    await undo.undo(result.commandId);
    expect([await pending(deleted), await mentions(deleted), await pending(unrelated), await mentions(unrelated), await pending(dismissed)], before);
  });

  test('undo 本身的撤销尚未定义，按保守规则 stale 且不写数据', () async {
    final c = await publish('小王');
    final result = await confirm(c, const NewPerson(remember: false));
    final id = await undo.undo(result.commandId), before = await dump();
    await expectLater(undo.undo(id), rejected('stale'));
    expect(await dump(), before);
  });

  test('无关命令参数损坏不影响依赖筛选和当前撤销', () async {
    final c = await publish('小王');
    final result = await confirm(c, const NewPerson(remember: false));
    final unrelated = await s.tx(() => CommandJournal(s).record('unrelated'));
    await s.x("UPDATE command_log SET args_json='{broken' WHERE id=?", [unrelated]);
    await undo.undo(result.commandId);
    expect((await pending(c))['state'], 'open');
    expect((await s.q('SELECT args_json, undone_utc_ms FROM command_log WHERE id=?', [unrelated])).single, {'args_json': '{broken', 'undone_utc_ms': null});
  });

  test('后来另一卡 ExistingPerson 使用新人物：撤销原确认不归档人物，不改后来绑定', () async {
    final a = await publish('小王');
    final first = await confirm(a, const NewPerson());
    final b = await publish('张哥');
    final second = await confirm(b, ExistingPerson(first.personId!, remember: false));
    final personBefore = await s.q('SELECT * FROM people WHERE id=?', [first.personId]);
    final bindingBefore = await s.q('SELECT * FROM card_person_overrides WHERE origin_command_id=?', [second.commandId]);
    await undo.undo(first.commandId);
    expect(await s.q('SELECT * FROM people WHERE id=?', [first.personId]), personBefore);
    expect(await s.q('SELECT * FROM card_person_overrides WHERE origin_command_id=?', [second.commandId]), bindingBefore);
    expect((await mentions(b)).single['person_id'], first.personId);
    expect((await pending(b))['state'], 'accepted');
    expect((await s.q('SELECT undone_utc_ms FROM command_log WHERE id=?', [second.commandId])).single['undone_utc_ms'], isNull);
  });

  test('撤销 ExistingPerson 加别名：人物不变，两张卡恢复待确认', () async {
    await addPerson('P');
    final before = await s.q('SELECT * FROM people');
    final a = await publish('小王'), b = await publish('小王');
    final result = await confirm(a, const ExistingPerson('P'));
    final undoId = await undo.undo(result.commandId);
    await assertRevoked('card_person_overrides', result.commandId, undoId);
    await assertRevoked('person_aliases', result.commandId, undoId);
    expect(await s.q('SELECT * FROM people'), before);
    expect((await pending(a))['state'], 'open');
    expect((await pending(b))['state'], 'open');
  });

  test('撤销 NotAPerson：规则与删除覆盖作废，本卡和其它卡重新提问', () async {
    final a = await publish('小王'), b = await publish('小王');
    final pa = await pending(a), pb = await pending(b);
    final result = await confirm(a, const NotAPerson());
    expect(await mentions(a), isEmpty);
    expect(await mentions(b), isEmpty);
    final undoId = await undo.undo(result.commandId);
    await assertRevoked('rejection_rules', result.commandId, undoId);
    await assertRevoked('card_person_overrides', result.commandId, undoId);
    await assertReopened(a, pa['id']);
    await assertReopened(b, pb['id']);
  });

  test('规则生效后新发布且从未有 pending 的卡，撤销时也按当前观察恢复', () async {
    final a = await publish('小王');
    final result = await confirm(a, const NotAPerson());
    final b = await publish('小王');
    expect(await s.q('SELECT id FROM pending_confirmations WHERE card_id=?', [b]), isEmpty);
    expect(await mentions(b), isEmpty);
    await undo.undo(result.commandId);
    expect((await pending(b))['state'], 'open');
    expect((await mentions(b)).single['person_id'], isNull);
  });

  test('别名生效后新发布且从未有 pending 的卡，撤销时回到待确认', () async {
    await addPerson('P');
    final a = await publish('小王');
    final result = await confirm(a, const ExistingPerson('P'));
    final b = await publish('小王');
    expect(await s.q('SELECT id FROM pending_confirmations WHERE card_id=?', [b]), isEmpty);
    await undo.undo(result.commandId);
    expect((await pending(b))['state'], 'open');
    expect((await mentions(b)).single['person_id'], isNull);
  });

  test('再次记住新建别名，旧行逐字段不变；撤销只作废本次新行', () async {
    await addPerson('P');
    final oldOrigin = await s.tx(() => CommandJournal(s).record('seedAlias'));
    final oldRevoke = await s.tx(() => CommandJournal(s).record('revokeAlias'));
    await s.x("INSERT INTO person_aliases (id, person_id, alias, alias_norm, source, created_utc_ms, origin_command_id, revoked_by_command_id, revoked_utc_ms) VALUES ('alias', 'P', '小王', '小王', 'user', 1, ?, ?, 2)", [oldOrigin, oldRevoke]);
    final old = await s.q('SELECT * FROM person_aliases');
    final c = await publish('小王');
    final result = await confirm(c, const ExistingPerson('P'));
    final created = (await s.q('SELECT * FROM person_aliases WHERE origin_command_id=?', [result.commandId])).single;
    expect(created['id'], isNot('alias'));
    expect(created['revoked_utc_ms'], isNull);
    expect(await s.q("SELECT * FROM person_aliases WHERE id='alias'"), old);
    final undoId = await undo.undo(result.commandId);
    expect(await s.q("SELECT * FROM person_aliases WHERE id='alias'"), old);
    await assertRevoked('person_aliases', result.commandId, undoId);
    expect(await s.q('SELECT id FROM person_aliases'), hasLength(2));
    expect((await pending(c))['state'], 'open');
  });

  test('再次拒绝新建规则，旧行逐字段不变；撤销只作废本次新行', () async {
    await s.x("INSERT INTO rejection_rules (id, kind, rule_key, rejected_utc_ms, revoked_utc_ms) VALUES ('rule', 'not_a_person', '小王', 1, 2)");
    final old = await s.q('SELECT * FROM rejection_rules');
    final c = await publish('小王');
    final result = await confirm(c, const NotAPerson());
    final created = (await s.q('SELECT * FROM rejection_rules WHERE origin_command_id=?', [result.commandId])).single;
    expect(created['id'], isNot('rule'));
    expect(created['revoked_utc_ms'], isNull);
    final undoId = await undo.undo(result.commandId);
    expect(await s.q("SELECT * FROM rejection_rules WHERE id='rule'"), old);
    await assertRevoked('rejection_rules', result.commandId, undoId);
    expect(await s.q('SELECT id FROM rejection_rules'), hasLength(2));
    expect((await pending(c))['state'], 'open');
  });

  test('已有活动别名未被本命令创建，撤销不得作废它', () async {
    await addPerson('P');
    await addPerson('Q');
    for (final p in ['P', 'Q']) {
      await s.x("INSERT INTO person_aliases (id, person_id, alias, alias_norm, source, created_utc_ms) VALUES (?, ?, '小王', '小王', 'confirm', 1)", [p, p]);
    }
    final before = await s.q('SELECT * FROM person_aliases ORDER BY id');
    final c = await publish('小王');
    final result = await confirm(c, const ExistingPerson('P'));
    await undo.undo(result.commandId);
    expect(await s.q('SELECT * FROM person_aliases ORDER BY id'), before);
    expect((await pending(c))['kind'], 'person_choice');
  });

  test('撤销两次 stale，第二次库完全不变', () async {
    final c = await publish('小王');
    final result = await confirm(c, const NewPerson(remember: false));
    await undo.undo(result.commandId);
    final before = await dump();
    await expectLater(undo.undo(result.commandId), rejected('stale'));
    expect(await dump(), before);
  });

  test('不存在或已删除卡片的命令 stale，库不变', () async {
    final empty = await dump();
    await expectLater(undo.undo('missing'), rejected('stale'));
    expect(await dump(), empty);
    final c = await publish('小王');
    final result = await confirm(c, const NewPerson(remember: false));
    await cards.deleteCard(c);
    final before = await dump();
    await expectLater(undo.undo(result.commandId), rejected('stale'));
    expect(await dump(), before);
  });

  test('同卡 revision 已改变时 stale，不撤回新版上可能已重映射的修改', () async {
    final c = await publish('小王');
    final result = await confirm(c, const NewPerson(remember: false));
    await cards.editCard(c, '小王走了。', expectedRevision: 1);
    final before = await dump();
    await expectLater(undo.undo(result.commandId), rejected('stale'));
    expect(await dump(), before);
  });

  test('后续命令作废原覆盖：later_changes；includeLater 按最新到最旧撤销整条链', () async {
    final c = await publish('小王'), p = await pending(c);
    final original = await confirm(c, const NewPerson(remember: false));
    final binding = (await s.q('SELECT * FROM card_person_overrides')).single;
    Future<String> reset(String oldId) => s.tx(() async {
      final log = CommandJournal(s);
      final id = await log.record('resetOverride', cardId: c, expectedRevision: 1);
      await log.revoke('card_person_overrides', oldId, id);
      await log.insertOwned('card_person_overrides', id, {'id': s.newId(), 'card_id': c, 'base_revision': 1,
        'target_kind': 'person_binding', 'target_signature': binding['target_signature'], 'operation': 'reset', 'created_utc_ms': s.now,
        'anchor_start': 0, 'anchor_end': 0, 'anchor_text': '', 'anchor_before': '', 'anchor_after': ''});
      return id;
    });
    final middle = await reset(binding['id'] as String);
    final middleRow = (await s.q('SELECT id FROM card_person_overrides WHERE origin_command_id=?', [middle])).single['id'] as String;
    final last = await reset(middleRow);
    final before = await dump();
    await expectLater(undo.undo(original.commandId), rejected('later_changes'));
    expect(await dump(), before);
    final id = await undo.undo(original.commandId, includeLater: true);
    expect((await args(id))['commandIds'], [last, middle, original.commandId]);
    for (final command in [last, middle, original.commandId]) {
      expect((await s.q('SELECT undone_by_command_id FROM command_log WHERE id=?', [command])).single['undone_by_command_id'], id);
      await assertRevoked('card_person_overrides', command, id);
    }
    await assertReopened(c, p['id']);
    expect((await s.q('SELECT archived_utc_ms FROM people WHERE id=?', [original.personId])).single['archived_utc_ms'], s.now);
  });

  test('撤销作废命令还原旧覆盖、别名、拒绝规则和 user_relations', () async {
    await addPerson('P');
    await addPerson('Q');
    final c = await publish('小王');
    final first = await confirm(c, const ExistingPerson('P'));
    final binding = (await s.q('SELECT * FROM card_person_overrides')).single;
    final alias = (await s.q('SELECT * FROM person_aliases')).single;
    final seed = CommandJournal(s);
    await seed.insertOwned('rejection_rules', first.commandId, {'id': 'r', 'kind': 'not_a_person', 'rule_key': '其它', 'rejected_utc_ms': s.now});
    await seed.insertOwned('user_relations', first.commandId, {'relation_key': 'rel', 'a_person_id': 'P', 'b_person_id': 'Q', 'kind': 'friend', 'directed': 0, 'state': 'active', 'created_utc_ms': s.now});
    final before = {for (final t in commandOwnedTables) t: await s.q('SELECT * FROM $t ORDER BY ${commandRowKey(t)}')};
    final resetId = await s.tx(() async {
      final id = await seed.record('resetOverride', cardId: c, expectedRevision: 1);
      for (final entry in {'card_person_overrides': binding['id'], 'person_aliases': alias['id'], 'rejection_rules': 'r', 'user_relations': 'rel'}.entries) {
        await seed.revoke(entry.key, entry.value as String, id);
      }
      return id;
    });
    await undo.undo(resetId);
    for (final t in commandOwnedTables) { expect(await s.q('SELECT * FROM $t ORDER BY ${commandRowKey(t)}'), before[t]); }
    expect((await mentions(c)).single['person_id'], 'P');
  });

  test('作废原别名后再记住新行，也属于 later_changes；includeLater 完整撤销', () async {
    await addPerson('P');
    final a = await publish('小王');
    final original = await confirm(a, const ExistingPerson('P'));
    final alias = (await s.q('SELECT * FROM person_aliases')).single;
    final revokeId = await s.tx(() async {
      final id = await CommandJournal(s).record('resetOverride', cardId: a, expectedRevision: 1);
      await CommandJournal(s).revoke('person_aliases', alias['id'] as String, id);
      return id;
    });
    final b = await publish('小王');
    final later = await confirm(b, const ExistingPerson('P'));
    await expectLater(undo.undo(original.commandId), rejected('later_changes'));
    final id = await undo.undo(original.commandId, includeLater: true);
    expect((await args(id))['commandIds'], [later.commandId, revokeId, original.commandId]);
    expect((await pending(a))['state'], 'open');
    expect((await pending(b))['state'], 'open');
    expect(await s.q('SELECT id FROM person_aliases'), hasLength(2));
    await assertRevoked('person_aliases', original.commandId, id);
    await assertRevoked('person_aliases', later.commandId, id);
  });

  for (final table in ['person_aliases', 'rejection_rules']) {
    for (final undoRemembrance in [true, false]) {
      test('$table：再记住→作废→再记住，撤销${undoRemembrance ? '再记住者 X' : '作废者 Y'}的闭包与行状态完整', () async {
        await addPerson('P');
        final journal = CommandJournal(s);
        // 旧行 r0 已被作废；X、Z 均新建同键行，不能复用 r0。
        await s.tx(() async {
          final origin = await journal.record('seed');
          final revoke = await journal.record('resetOverride');
          await journal.insertOwned(table, origin, table == 'person_aliases'
              ? {'id': 'old', 'person_id': 'P', 'alias': '小王', 'alias_norm': '小王', 'source': 'user', 'created_utc_ms': s.now}
              : {'id': 'old', 'kind': 'not_a_person', 'rule_key': '小王', 'rejected_utc_ms': s.now});
          await journal.revoke(table, 'old', revoke);
        });
        final old = await s.q("SELECT * FROM $table WHERE id='old'");
        final a = await publish('小王');
        final choice = table == 'person_aliases' ? const ExistingPerson('P') : const NotAPerson();
        final x = await confirm(a, choice);
        final firstRow = (await s.q('SELECT * FROM $table WHERE origin_command_id=?', [x.commandId])).single;
        final y = await s.tx(() async {
          final id = await journal.record('resetOverride', cardId: a, expectedRevision: 1);
          await journal.revoke(table, firstRow['id'] as String, id);
          return id;
        });
        final b = await publish('小王');
        final z = await confirm(b, choice);
        final latestRow = (await s.q('SELECT * FROM $table WHERE origin_command_id=?', [z.commandId])).single;
        expect({firstRow['id'], latestRow['id'], 'old'}, hasLength(3));
        final target = undoRemembrance ? x.commandId : y;
        final before = await dump();
        await expectLater(undo.undo(target), rejected('later_changes'));
        expect(await dump(), before);
        final undoId = await undo.undo(target, includeLater: true);
        final expected = [z.commandId, y, if (undoRemembrance) x.commandId];
        expect((await args(undoId))['commandIds'], expected);
        for (final command in expected) {
          expect((await s.q('SELECT undone_by_command_id FROM command_log WHERE id=?', [command])).single['undone_by_command_id'], undoId);
        }
        expect(await s.q("SELECT * FROM $table WHERE id='old'"), old);
        await assertRevoked(table, z.commandId, undoId);
        if (undoRemembrance) {
          await assertRevoked(table, x.commandId, undoId);
          expect(await s.q('SELECT id FROM $table WHERE revoked_utc_ms IS NULL'), isEmpty);
          expect((await pending(a))['state'], 'open');
          expect((await pending(b))['state'], 'open');
        } else {
          expect(await s.q('SELECT * FROM $table WHERE origin_command_id=?', [x.commandId]), [firstRow]);
          expect((await s.q('SELECT undone_utc_ms FROM command_log WHERE id=?', [x.commandId])).single['undone_utc_ms'], isNull);
          expect((await pending(a))['state'], table == 'person_aliases' ? 'accepted' : 'rejected');
          expect((await pending(b))['state'], 'expired');
          if (table == 'person_aliases') {
            expect((await mentions(b)).single['person_id'], 'P');
          } else {
            expect(await mentions(b), isEmpty);
          }
        }
      });
    }
  }

  test('只还原同键冲突命令的旧行，不误连不同人物/作用域/上下文/规则种类', () async {
    await addPerson('P');
    await addPerson('Q');
    await addPerson('R');
    final c = await publish('小王');
    final journal = CommandJournal(s);
    final seed = await s.tx(() => journal.record('seed', cardId: c, expectedRevision: 1));
    await journal.insertOwned('person_aliases', seed, {'id': 'old', 'person_id': 'P', 'alias': '老师', 'alias_norm': '老师', 'source': 'user', 'created_utc_ms': s.now});
    await journal.insertOwned('rejection_rules', seed, {'id': 'oldRule', 'kind': 'not_a_person', 'rule_key': 'same', 'rejected_utc_ms': s.now});
    final revoke = await s.tx(() async {
      final id = await journal.record('resetOverride', cardId: c, expectedRevision: 1);
      await journal.revoke('person_aliases', 'old', id);
      await journal.revoke('rejection_rules', 'oldRule', id);
      return id;
    });
    final unrelated = await s.tx(() => journal.record('later'));
    for (final row in [
      {'id': 'otherPerson', 'person_id': 'Q', 'scope': 'global', 'context_person_id': null},
      {'id': 'otherScope', 'person_id': 'P', 'scope': 'with_context', 'context_person_id': 'Q'},
      {'id': 'otherContext', 'person_id': 'P', 'scope': 'with_context', 'context_person_id': 'R'},
    ]) {
      await journal.insertOwned('person_aliases', unrelated, {...row, 'alias': '老师', 'alias_norm': '老师', 'source': 'user', 'created_utc_ms': s.now});
    }
    await journal.insertOwned('rejection_rules', unrelated, {'id': 'otherRule', 'kind': 'relation', 'rule_key': 'same', 'rejected_utc_ms': s.now});
    final before = await s.q('SELECT * FROM person_aliases WHERE origin_command_id=? ORDER BY id', [unrelated]);
    final undoId = await undo.undo(revoke);
    expect((await args(undoId))['commandIds'], [revoke]);
    expect(await s.q('SELECT * FROM person_aliases WHERE origin_command_id=? ORDER BY id', [unrelated]), before);
    expect((await s.q("SELECT revoked_utc_ms FROM person_aliases WHERE id='old'")).single['revoked_utc_ms'], isNull);
    expect((await s.q("SELECT revoked_utc_ms FROM rejection_rules WHERE id='oldRule'")).single['revoked_utc_ms'], isNull);
  });

  test('来源命令随彻底删卡置空后，撤销作废者只清标记，不写回已删除的来源 ID', () async {
    await addPerson('P');
    final sourceCard = await publish('小王');
    final creator = await confirm(sourceCard, const ExistingPerson('P'));
    final alias = (await s.q('SELECT * FROM person_aliases')).single;
    final survivor = await publish('小李');
    final revoker = await s.tx(() async {
      final id = await CommandJournal(s).record('resetOverride', cardId: survivor, expectedRevision: 1);
      await CommandJournal(s).revoke('person_aliases', alias['id'] as String, id);
      return id;
    });
    await s.x('DELETE FROM cards WHERE id=?', [sourceCard]);
    expect(await s.q('SELECT id FROM command_log WHERE id=?', [creator.commandId]), isEmpty);
    expect((await s.q('SELECT origin_command_id FROM person_aliases')).single['origin_command_id'], isNull);
    await undo.undo(revoker);
    expect((await s.q('SELECT origin_command_id, revoked_by_command_id, revoked_utc_ms FROM person_aliases')).single,
        {'origin_command_id': null, 'revoked_by_command_id': null, 'revoked_utc_ms': null});
    expect(await s.q('PRAGMA foreign_key_check'), isEmpty);
  });

  test('作废命令随彻底删卡置空后，再记住与撤销均不改旧行来源或旧撤销状态', () async {
    await addPerson('P');
    final c = await publish('小王');
    final creator = await confirm(c, const ExistingPerson('P'));
    final row = (await s.q('SELECT * FROM person_aliases')).single;
    final revokedCard = await publish('小李');
    final revoker = await s.tx(() async {
      final id = await CommandJournal(s).record('resetOverride', cardId: revokedCard, expectedRevision: 1);
      await CommandJournal(s).revoke('person_aliases', row['id'] as String, id);
      return id;
    });
    await s.x('DELETE FROM cards WHERE id=?', [revokedCard]);
    expect(await s.q('SELECT id FROM command_log WHERE id=?', [revoker]), isEmpty);
    final old = await s.q('SELECT * FROM person_aliases WHERE id=?', [row['id']]);
    expect(old.single['revoked_by_command_id'], isNull);
    expect(old.single['revoked_utc_ms'], isNotNull);
    final newCard = await publish('小王');
    final newer = await confirm(newCard, const ExistingPerson('P'));
    await undo.undo(newer.commandId);
    expect(await s.q('SELECT * FROM person_aliases WHERE id=?', [row['id']]), old);
    expect(old.single['origin_command_id'], creator.commandId);
    expect(await s.q('PRAGMA foreign_key_check'), isEmpty);
  });

  test('撤销时重建失败，日志/作废标记/人物/待确认/投影全部回滚，原异常传播', () async {
    final c = await publish('小王');
    final result = await confirm(c, const NewPerson(remember: false));
    await db.customStatement('''
      CREATE TRIGGER fail_undo BEFORE INSERT ON card_people
      WHEN NEW.person_id IS NULL
      BEGIN SELECT RAISE(ABORT, 'undo rebuild failed'); END
    ''');
    final before = await dump();
    await expectLater(undo.undo(result.commandId), throwsA(isA<SqliteException>().having((e) => e.message, 'message', contains('undo rebuild failed'))));
    expect(await dump(), before);
  });

  test('重识别后撤销，待确认以当前 generation 重开，可用新代际再次确认', () async {
    final c = await publish('小王'), p = await pending(c);
    final first = await confirm(c, const NewPerson(remember: false));
    await cards.reanalyze(c);
    fx.script.add((_) => (error: null, raw: extraction('小王来了。', [person('p', '小王')], [[mention('p')]])));
    expect(await runner.runNext(), RunResult.done);
    await undo.undo(first.commandId);
    expect([(await pending(c))['id'], (await pending(c))['generation'], (await pending(c))['state']], [p['id'], 2, 'open']);
    final before = await dump();
    await expectLater(people.confirmPerson(p['id'] as String, const NewPerson(remember: false), generation: 1), rejected('stale'));
    expect(await dump(), before);
    final next = await people.confirmPerson(p['id'] as String, const NewPerson(remember: false), generation: 2);
    expect(next.commandId, isNot(first.commandId));
    expect(next.personId, isNot(first.personId));
    expect((await pending(c))['state'], 'accepted');
    expect((await mentions(c)).single['person_id'], next.personId);
  });
}
