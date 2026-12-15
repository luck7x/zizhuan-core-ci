import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:drift/native.dart';
import 'package:test/test.dart';
import 'package:timezone/data/latest.dart' as tzdata;
import 'package:zizhuan_core/cards/src/cards.dart';
import 'package:zizhuan_core/base/src/clock.dart';
import 'package:zizhuan_core/base/src/ids.dart';
import 'package:zizhuan_core/infra/src/db/database.dart';
import 'package:zizhuan_core/people/src/domain/generic_terms.dart';
import 'package:zizhuan_core/people/src/domain/identity.dart';
import 'package:zizhuan_core/infra/src/db/store.dart';
import 'package:zizhuan_core/people/src/projection/card_people_rebuild.dart';

import '../support/people_source.dart';
import 'package:zizhuan_core/assembly/assembly.dart';

void main() {
  setUpAll(tzdata.initializeTimeZones);
  late AppDb db;
  late Store s;
  late FakeClock clock;
  late CardCommands cmd;

  setUp(() {
    db = assembledDb(NativeDatabase.memory());
    clock = FakeClock(DateTime.utc(2026, 11, 16, 12).millisecondsSinceEpoch);
    s = assembledStore(db, clock, newId: sequentialIds('n'));
    cmd = cardCommands(s);
  });
  tearDown(() => db.close());

  Future<String> publish(String text, Map raw) async {
    final c = await cmd.writeCard(text);
    await publishSource(s, c, raw);
    return c;
  }

  Future<void> reanalyze(String card, Map raw) => republishSource(s, card, raw);
  Future<void> rebuild(String card) => s.tx(() => rebuildCardPeople(s, card));
  Future<List<List<Row>>> sourceRows() async => [
        for (final table in ['card_people_state', 'card_person_refs', 'card_person_occurrences', 'card_person_segments']) await s.q('SELECT * FROM $table ORDER BY rowid'),
      ];
  Future<Map> projectionRows(String card) async => {
    'people': await s.q('SELECT * FROM card_people WHERE card_id=? ORDER BY id', [card]),
    'pending': await s.q('SELECT * FROM pending_confirmations WHERE card_id=? ORDER BY id', [card]),
    'source': await sourceRows(),
  };
  Future<List<Row>> pending() => s.q('SELECT * FROM pending_confirmations ORDER BY rowid');
  Future<List<Row>> mentions() => s.q('SELECT segment AS ordinal, person_id, pending_key AS pending_person_key, role, surface, descriptor, source '
      'FROM card_people ORDER BY segment, surface, descriptor');
  Future<List<Row>> spans() => s.q('SELECT m.segment AS ordinal, j.value ->> 0 AS span_start, j.value ->> 1 AS span_end '
      'FROM card_people m, json_each(m.spans_json) j ORDER BY m.segment, span_start');
  Future<void> addPerson(String id, {String? into}) => s.x(
      'INSERT INTO people (id, display_name, palette_id, confirmed_utc_ms, merged_into) VALUES (?, ?, 0, ?, ?)', [id, '人物$id', s.now, into]);
  Future<void> alias(String id, String name, {String? context, bool revoked = false}) => s.x(
      "INSERT INTO person_aliases (id, person_id, alias, alias_norm, scope, context_person_id, source, created_utc_ms, revoked_utc_ms) VALUES (?, ?, ?, ?, ?, ?, 'confirm', ?, ?)",
      [s.newId(), id, name, normalizePersonText(name), context == null ? 'global' : 'with_context', context, s.now, revoked ? s.now : null]);
  Future<void> bind(String card, String key, String id, {String? rowId, String state = 'ok', String operation = 'set', bool revoked = false}) => s.x(
      'INSERT INTO card_person_overrides (id, card_id, base_revision, target_kind, target_signature, operation, value_json, remap_state, created_utc_ms, revoked_utc_ms, '
      'anchor_start, anchor_end, anchor_text, anchor_before, anchor_after) ' // 绑定不看锚点；人工层的行必须有（v7）
      "VALUES (?, ?, 1, 'person_binding', ?, ?, ?, ?, ?, ?, 0, 0, '', '', '')",
      [rowId ?? s.newId(), card, 'pending:$key', operation, operation == 'set' ? jsonEncode({'person_id': id}) : null, state, s.now, revoked ? s.now : null]);

  group('规范化', () {
    test('只去首尾空白、统一宽度，不去称呼、不折叠大小写或繁简', () {
      expect(normalizePersonText('　小Ａ 张　'), '小A 张');
      expect(normalizePersonText('老張'), '老張');
      expect(normalizePersonText('阿A'), isNot(normalizePersonText('阿a')));
      expect(normalizePersonText('①'), '①');
    });

    test('半角假名、浊音与全角假名一致', () {
      expect(normalizePersonText('ｶﾞｯﾂ'), normalizePersonText('ガッツ'));
    });

    test('pending key 严格使用 JSON 三元组 UTF-8 的 SHA-1', () {
      expect(pendingPersonKey('c', ' Ａ ', '　同事 '), sha1.convert(utf8.encode(jsonEncode(['c', 'A', '同事']))).toString());
      expect(pendingPersonKey('c1', '小张', ''), isNot(pendingPersonKey('c2', '小张', '')));
    });

    test('泛称、带限定词和单独亲属称谓的边界', () {
      for (final term in [...genericTerms, '表姐的男朋友', '小张的妈妈', '我同事', '他女朋友', '新同事', '隔壁老师', '男同学', '邻居阿姨', '大哥']) {
        expect(isGenericPersonTerm(term), isTrue, reason: term);
      }
      for (final term in ['妈妈', '爸爸', '外婆', '我妈', '小张', '老王', '阿明', '陈老师', '王阿姨', '张师傅', '李医生', '王姐', '小王', '老李', '阿杰', '王妈妈', '欧阳老师']) {
        expect(isGenericPersonTerm(term), isFalse, reason: term);
      }
    });
  });

  group('提及投影', () {
    test('含分隔符的不同写法/说明不再共用 pending key，两个提及和待确认都保留', () async {
      const text = 'A|B和A聊天。';
      final c = await publish(text, extraction(text, [person('p1', 'A|B', 'C'), person('p2', 'A', 'B|C')], [[mention('p1'), mention('p2')]]));
      final first = pendingPersonKey(c, 'A|B', 'C'), second = pendingPersonKey(c, 'A', 'B|C');
      expect(first, isNot(second));
      expect((await mentions()).map((m) => m['pending_person_key']).toSet(), {first, second});
      expect((await pending()).map((p) => p['dedupe_key']).toSet(), {'person:$first', 'person:$second'});
      expect(await mentions(), hasLength(2));
    });

    test('段内同名的全部位置都保留，位置为卡片绝对 UTF-16 下标', () async {
      const text = '开场。小张找小张，小张笑了。';
      await publish(text, extraction(text, [person('p', '小张')], [[], [mention('p')]]));
      expect(await spans(), [
        {'ordinal': 1, 'span_start': 3, 'span_end': 5},
        {'ordinal': 1, 'span_start': 6, 'span_end': 8},
        {'ordinal': 1, 'span_start': 9, 'span_end': 11},
      ]);
      expect(await mentions(), hasLength(1));
    });

    test('两个 ref 规范化后同人：去重、参与优先、位置并集，发布成功', () async {
      const text = 'Ａ找A。';
      await publish(text, extraction(text, [person('p1', 'Ａ', '同事'), person('p2', 'A', ' 同事 ')], [[mention('p1'), mention('p2', 'participant')]]));
      expect(await mentions(), hasLength(1));
      expect((await mentions()).single['role'], 'participant');
      expect(await spans(), [
        {'ordinal': 0, 'span_start': 0, 'span_end': 1},
        {'ordinal': 0, 'span_start': 2, 'span_end': 3},
      ]);
      expect(await pending(), hasLength(1));
    });

    test('相同 ref 重复：参与优先且每个位置只写一次', () async {
      const text = '小张来了。';
      await publish(text, extraction(text, [person('p', '小张')], [[mention('p'), mention('p', 'participant'), mention('p')]]));
      expect((await mentions()).single['role'], 'participant');
      expect(await spans(), hasLength(1));
    });

    test('同名不同说明保留不同 pending key', () async {
      const text = '小张来了。';
      final c = await publish(text, extraction(text, [person('p1', '小张', '同事'), person('p2', '小张', '同学')], [[mention('p1'), mention('p2')]]));
      expect((await mentions()).map((m) => m['pending_person_key']).toSet(), {
        pendingPersonKey(c, '小张', '同事'), pendingPersonKey(c, '小张', '同学'),
      });
      expect(await pending(), hasLength(2));
    });

    test('空白的写法和"我"不进结果，也不产生待确认；其余照常', () async {
      const text = '今天 天气好。　我和小张聊天。';
      await publish(text, extraction(text, [person('space', ' '), person('wide', '　'), person('empty', ''), person('self', '我'), person('valid', '小张')],
          [[mention('space'), mention('empty')], [mention('wide'), mention('self'), mention('valid')]]));
      expect((await mentions()).single['surface'], '小张');
      expect(await spans(), [{'ordinal': 1, 'span_start': 10, 'span_end': 12}]);
      expect((jsonDecode((await pending()).single['payload_json'] as String) as Map)['alias_norm'], '小张');
    });

    test('跨段规范化写法同键，但每段保留实际 surface', () async {
      const text = 'Ａ来了。A走了。';
      await publish(text, extraction(text, [person('p1', 'Ａ'), person('p2', 'A')], [[mention('p1')], [mention('p2')]]));
      expect((await mentions()).map((m) => m['surface']), ['Ａ', 'A']);
      expect((await mentions()).map((m) => m['pending_person_key']).toSet(), hasLength(1));
      expect(await pending(), hasLength(1));
    });
  });

  group('S4 在重建时求值', () {
    test('别名唯一命中绑定，source=ai；不自动创建人物', () async {
      await addPerson('P');
      await alias('P', '小张');
      const text = '小张来了。';
      await publish(text, extraction(text, [person('p', '小张')], [[mention('p')]]));
      expect((await mentions()).single, containsPair('person_id', 'P'));
      expect((await mentions()).single['source'], 'ai');
      expect((await mentions()).single['pending_person_key'], isNull);
      expect(await pending(), isEmpty);
      expect(await s.q('SELECT id FROM people'), [{'id': 'P'}]);
    });

    test('别名多命中列稳定排序候选；descriptor 不擅自排除候选', () async {
      await addPerson('B');
      await addPerson('A');
      await alias('B', '小张');
      await alias('A', '小张');
      const text = '小张来了。';
      await publish(text, extraction(text, [person('p', '小张', '同事')], [[mention('p')]]));
      final row = (await pending()).single;
      expect(row['kind'], 'person_choice');
      expect((jsonDecode(row['payload_json'] as String) as Map)['candidates'], [
        {'person_id': 'A', 'display_name': '人物A'}, {'person_id': 'B', 'display_name': '人物B'},
      ]);
      expect((await mentions()).single['person_id'], isNull);
    });

    test('无命中创建 new_person，payload 包含确认所需上下文', () async {
      const text = '小张来了。小张走了。';
      final c = await publish(text, extraction(text, [person('p', '小张', '同事')], [[mention('p')], [mention('p')]]));
      final row = (await pending()).single;
      expect(row['kind'], 'new_person');
      expect(jsonDecode(row['payload_json'] as String), {
        ...{'card_id': c, 'card_revision': 1, 'generation': 1, 'observation_id': (await versionOf(s, c)).observationId},
        'pending_person_key': pendingPersonKey(c, '小张', '同事'), 'alias': '小张', 'alias_norm': '小张',
        'descriptor': '同事', 'descriptor_norm': '同事', 'segment_text': '小张来了。',
        'segment_texts': ['小张来了。', '小张走了。'], 'candidates': [], 'is_generic': false,
      });
      expect(await s.q('SELECT * FROM people'), isEmpty);
    });

    test('泛称和带限定词不做 global 绑定，单独亲属称谓可以', () async {
      await addPerson('P');
      for (final name in ['老师', '小张的妈妈', '妈妈']) {
        await alias('P', name);
      }
      const text = '老师和小张的妈妈、妈妈聊天。';
      await publish(text, extraction(text, [person('p1', '老师'), person('p2', '小张的妈妈'), person('p3', '妈妈')], [[mention('p1'), mention('p2'), mention('p3')]]));
      final ms = await mentions();
      expect(ms.where((m) => m['person_id'] == 'P').single['surface'], '妈妈');
      expect(await pending(), hasLength(2));
      expect((await pending()).every((p) => (jsonDecode(p['payload_json'] as String) as Map)['is_generic'] == true), isTrue);
    });

    test('with_context 只在 X 本卡解析成功时生效，不依赖段序', () async {
      await addPerson('X');
      await addPerson('T');
      await alias('X', '小张');
      await alias('T', '老师', context: 'X');
      const alone = '老师来了。';
      final c1 = await publish(alone, extraction(alone, [person('t', '老师')], [[mention('t')]]));
      expect((await mentions()).single['person_id'], isNull);
      const together = '老师来了。小张来了。';
      final c2 = await publish(together, extraction(together, [person('t', '老师'), person('x', '小张')], [[mention('t')], [mention('x')]]));
      expect(await s.q('SELECT segment AS ordinal, person_id FROM card_people WHERE card_id=? ORDER BY segment', [c2]), [
        {'ordinal': 0, 'person_id': 'T'}, {'ordinal': 1, 'person_id': 'X'},
      ]);
      expect((await pending()).single['card_id'], c1, reason: '别的卡出现 X 不会替本卡提供上下文');
    });

    test('上下文未解析和两个上下文都生效时分别保持新人物/选择候选', () async {
      for (final id in ['X', 'Y', 'T', 'U']) { await addPerson(id); }
      await alias('T', '老师', context: 'X');
      await alias('U', '老师', context: 'Y');
      const text = '老师和小张、小李聊天。';
      final raw = extraction(text, [person('t', '老师'), person('x', '小张'), person('y', '小李')], [[mention('t'), mention('x'), mention('y')]]);
      final c = await publish(text, raw);
      expect((await pending()).every((p) => p['kind'] == 'new_person'), isTrue);
      await alias('X', '小张');
      await alias('Y', '小李');
      await rebuild(c);
      final open = (await pending()).where((p) => p['state'] == 'open').single;
      expect(open['kind'], 'person_choice');
      expect((jsonDecode(open['payload_json'] as String) as Map)['candidates'], [
        {'person_id': 'T', 'display_name': '人物T'}, {'person_id': 'U', 'display_name': '人物U'},
      ]);
    });

    test('上下文别名不互相证实；链式上下文按保守快照不递归', () async {
      for (final id in ['X', 'T', 'U']) { await addPerson(id); }
      await alias('X', '小张');
      await alias('T', '老师', context: 'X');
      await alias('U', '同事', context: 'T');
      const text = '小张和老师、同事聊天。';
      await publish(text, extraction(text, [person('x', '小张'), person('t', '老师'), person('u', '同事')], [[mention('x'), mention('t'), mention('u')]]));
      final ms = await mentions();
      expect(ms.where((m) => m['surface'] == '老师').single['person_id'], 'T');
      expect(ms.where((m) => m['surface'] == '同事').single['person_id'], isNull);
    });

    test('global 人物被上下文别名变为多候选后，不得继续作为其它别名的上下文', () async {
      for (final id in ['X', 'Y', 'U', 'T']) { await addPerson(id); }
      await alias('X', '小张');
      await alias('Y', '小李');
      await alias('U', '小张', context: 'Y');
      await alias('T', '老师', context: 'X');
      const text = '老师和小张、小李聊天。';
      await publish(text, extraction(text, [person('t', '老师'), person('x', '小张'), person('y', '小李')], [[mention('t'), mention('x'), mention('y')]]));
      final ms = await mentions();
      expect(ms.where((m) => m['surface'] == '小张').single['person_id'], isNull);
      expect(ms.where((m) => m['surface'] == '老师').single['person_id'], isNull);
      expect(ms.where((m) => m['surface'] == '小李').single['person_id'], 'Y');
    });

    test('not_a_person 优先于别名和绑定；撤销规则后重建恢复', () async {
      await addPerson('P');
      await alias('P', '小张');
      const text = '小张来了。';
      final c = await publish(text, extraction(text, [person('p', '小张')], [[mention('p')]]));
      await bind(c, pendingPersonKey(c, '小张', ''), 'P');
      await s.x("INSERT INTO rejection_rules (id, kind, rule_key, rejected_utc_ms) VALUES ('r', 'not_a_person', '小张', ?)", [s.now]);
      await rebuild(c);
      expect(await mentions(), isEmpty);
      expect(await spans(), isEmpty);
      expect(await pending(), isEmpty);
      await s.x("UPDATE rejection_rules SET revoked_utc_ms=? WHERE id='r'", [s.now]);
      await rebuild(c);
      expect((await mentions()).single['person_id'], 'P');
      expect((await mentions()).single['source'], 'user');
    });

    test('模型提示：别名对上好几个人（其中有它）或对不上时用提示，提示的人合并了归到合并后的人；别名唯一对上别人时信别名', () async {
      for (final id in ['X', 'Y']) { await addPerson(id); }
      await addPerson('Z', into: 'X');
      await alias('X', '老张');
      await alias('Y', '老张');
      await alias('X', '小张');
      Future<String?> who(String text, String surface, String hint) async {
        final c = await publish(text, extraction(text, [person('p', surface, '', hint)], [[mention('p')]]));
        return (await s.q('SELECT person_id FROM card_people WHERE card_id=?', [c])).single['person_id'] as String?;
      }

      expect(await who('老张来了。', '老张', 'Y'), 'Y');
      expect(await who('对象来了。', '对象', 'Y'), 'Y');
      expect(await who('阿哲来了。', '阿哲', 'Z'), 'X');
      expect(await who('小张来了。', '小张', 'Y'), 'X');
      expect(await who('阿明来了。', '阿明', 'nobody'), isNull);
    });

    test('用户说过"不是人"的写法：只有模型提示对到档案里的人时留下', () async {
      await addPerson('X');
      await s.x("INSERT INTO rejection_rules (id, kind, rule_key, rejected_utc_ms) VALUES ('r', 'not_a_person', '对象', ?)", [s.now]);
      const text = '对象来了。';
      final a = await publish(text, extraction(text, [person('p', '对象', '', 'X')], [[mention('p')]]));
      final b = await publish(text, extraction(text, [person('p', '对象')], [[mention('p')]]));
      expect((await s.q('SELECT person_id FROM card_people WHERE card_id=?', [a])).single['person_id'], 'X');
      expect(await s.q('SELECT 1 FROM card_people WHERE card_id=?', [b]), isEmpty);
      expect(await s.q('SELECT 1 FROM pending_confirmations WHERE card_id=?', [b]), isEmpty);
    });

    test('person_binding 按卡和原始 pending key 生效，合并链归一且不改历史签名', () async {
      await addPerson('C');
      await addPerson('B', into: 'C');
      await addPerson('A', into: 'B');
      const text = '老师来了。老师走了。';
      final c = await publish(text, extraction(text, [person('p', '老师')], [[mention('p')], [mention('p')]]));
      final key = pendingPersonKey(c, '老师', '');
      await bind(c, key, 'A');
      final before = await s.q('SELECT * FROM card_person_overrides');
      await rebuild(c);
      expect((await mentions()).map((m) => m['person_id']), ['C', 'C']);
      expect((await mentions()).every((m) => m['source'] == 'user'), isTrue);
      expect(await s.q('SELECT * FROM card_person_overrides'), before);
      expect((await pending()).single['state'], 'expired');
    });

    test('绑定按 created,id 折叠，忽略撤销和无效重映射；reset 恢复待确认', () async {
      await addPerson('A');
      await addPerson('B');
      const text = '小张来了。';
      final c = await publish(text, extraction(text, [person('p', '小张')], [[mention('p')]]));
      final key = pendingPersonKey(c, '小张', '');
      await bind(c, key, 'B', rowId: 'b2');
      await bind(c, key, 'A', rowId: 'b1');
      await bind(c, key, 'A', rowId: 'b3', state: 'needs_review');
      await bind(c, key, 'A', rowId: 'b4', revoked: true);
      await rebuild(c);
      expect((await mentions()).single['person_id'], 'B');
      await bind(c, key, 'A', rowId: 'b5', operation: 'reset');
      await rebuild(c);
      expect((await mentions()).single['person_id'], isNull);
      expect((await pending()).single['state'], 'open');
    });

    test('两个写法及两条合并链解析到同人：合并角色和全部位置，不撞唯一约束', () async {
      await addPerson('C');
      await addPerson('A', into: 'C');
      await addPerson('B', into: 'C');
      await alias('A', '小张');
      await alias('B', '张哥');
      await alias('C', '小张'); // 多个别名行归到一个最终人物，仍是唯一命中
      const text = '小张找张哥。';
      await publish(text, extraction(text, [person('a', '小张'), person('b', '张哥')], [[mention('a'), mention('b', 'participant')]]));
      expect((await mentions()).single['person_id'], 'C');
      expect((await mentions()).single['role'], 'participant');
      expect(await spans(), hasLength(2));
      expect(await pending(), isEmpty);
    });

    test('同起点保留最长终点，不同起点的重叠范围都保留，位置为卡片绝对下标', () async {
      await addPerson('P');
      for (final name in ['小张', '小张三', '张三']) { await alias('P', name); }
      const text = '开场。小张三找小张。';
      await publish(text, extraction(text, [person('a', '小张'), person('b', '小张三'), person('c', '张三')],
          [[], [mention('a'), mention('b', 'participant'), mention('c')]]));
      expect((await mentions()).single['person_id'], 'P');
      expect((await mentions()).single['role'], 'participant');
      expect(await spans(), [
        {'ordinal': 1, 'span_start': 3, 'span_end': 6},
        {'ordinal': 1, 'span_start': 4, 'span_end': 6},
        {'ordinal': 1, 'span_start': 7, 'span_end': 9},
      ]);
    });

    test('撤销的别名不命中', () async {
      await addPerson('P');
      await alias('P', '小张', revoked: true);
      const text = '小张来了。';
      await publish(text, extraction(text, [person('p', '小张')], [[mention('p')]]));
      expect((await mentions()).single['person_id'], isNull);
      expect((await pending()).single['kind'], 'new_person');
    });

    test('合并链成环报数据错误，整个重建回滚', () async {
      await addPerson('A');
      await addPerson('B', into: 'A');
      await alias('A', '小张');
      const text = '小张和小李聊天。';
      final c = await publish(text, extraction(text, [person('p', '小张'), person('unresolved', '小李')], [[mention('p'), mention('unresolved')]]));
      final before = await projectionRows(c);
      await s.x("UPDATE people SET merged_into='B' WHERE id='A'");
      await expectLater(rebuild(c), throwsA(isA<StateError>().having((e) => e.message, 'message', contains('环'))));
      expect(await projectionRows(c), before);
    });

    test('发布时重建中途抛错：来源、人物结果、待确认全部回到发布前', () async {
      const text = '小张和小李聊天。';
      final raw = extraction(text, [person('a', '小张'), person('b', '小李')], [[mention('a'), mention('b')]]);
      final c = await publish(text, raw);
      await db.customStatement('''
        CREATE TRIGGER fail_s4_pending BEFORE UPDATE ON pending_confirmations
        WHEN NEW.dedupe_key='person:${pendingPersonKey(c, '小李', '')}'
        BEGIN SELECT RAISE(ABORT, 'S4 pending update failed'); END
      ''');
      final before = await projectionRows(c);
      await expectLater(publishSource(s, c, raw), throwsA(predicate((e) => '$e'.contains('S4 pending update failed'))));
      expect(await projectionRows(c), before);
    });
  });

  group('06 §6.4 状态机', () {
    test('open 更新 payload/revision/generation，编辑后 key、ID、created 不变', () async {
      const old = '小张来了。', next = '今天小张来了。';
      final c = await publish(old, extraction(old, [person('p', '小张')], [[mention('p')]]));
      final first = (await pending()).single;
      clock.advance(const Duration(seconds: 5));
      await cmd.editCard(c, next, expectedRevision: 1);
      await publishSource(s, c, extraction(next, [person('p', '小张')], [[mention('p')]]));
      final second = (await pending()).single;
      for (final field in ['id', 'dedupe_key', 'created_utc_ms']) { expect(second[field], first[field]); }
      expect([second['state'], second['card_revision'], second['generation'], second['resolved_utc_ms']], ['open', 2, 2, null]);
      expect((jsonDecode(second['payload_json'] as String) as Map)['segment_text'], next);
    });

    test('expired 重开复用行，清 resolved；重新识别未再生成时 open 过期', () async {
      const text = '小张来了。';
      final raw = extraction(text, [person('p', '小张')], [[mention('p')]]);
      final c = await publish(text, raw);
      final first = (await pending()).single;
      clock.advance(const Duration(seconds: 3));
      await reanalyze(c, extraction(text, [], [[]]));
      final expired = (await pending()).single;
      expect([expired['state'], expired['resolved_utc_ms']], ['expired', clock.ms]);
      clock.advance(const Duration(seconds: 3));
      await reanalyze(c, raw);
      final open = (await pending()).single;
      expect([open['id'], open['state'], open['resolved_utc_ms'], open['generation']], [first['id'], 'open', null, 3]);
      expect(open['created_utc_ms'], first['created_utc_ms']);
    });

    for (final state in ['accepted', 'rejected', 'dismissed']) {
      test('$state 永久保留整行，不更新、不另建、不再问', () async {
        const old = '小张来了。', next = '小张今天来了。';
        final c = await publish(old, extraction(old, [person('p', '小张')], [[mention('p')]]));
        await s.x('UPDATE pending_confirmations SET state=?, resolved_utc_ms=?', [state, s.now]);
        final before = await pending();
        clock.advance(const Duration(seconds: 5));
        await cmd.editCard(c, next, expectedRevision: 1);
        await publishSource(s, c, extraction(next, [person('p', '小张')], [[mention('p')]]));
        expect(await pending(), before);
        await reanalyze(c, extraction(next, [], [[]]));
        expect(await pending(), before);
      });
    }

    test('编辑后本轮不再生成的旧 open 过期，已处理历史不动', () async {
      const old = '小张和小李来了。', next = '小李来了。';
      final c = await publish(old, extraction(old, [person('a', '小张'), person('b', '小李')], [[mention('a'), mention('b')]]));
      final first = (await pending()).first;
      clock.advance(const Duration(seconds: 5));
      await cmd.editCard(c, next, expectedRevision: 1);
      await publishSource(s, c, extraction(next, [person('b', '小李')], [[mention('b')]]));
      expect((await pending()).first, allOf(containsPair('id', first['id']), containsPair('state', 'expired'), containsPair('resolved_utc_ms', clock.ms)));
      expect((await pending()).last['state'], 'open');
    });

    test('new_person 与 person_choice 共用去重键，候选变化更新同一 open 行', () async {
      const text = '小张来了。';
      final c = await publish(text, extraction(text, [person('p', '小张')], [[mention('p')]]));
      final id = (await pending()).single['id'];
      await addPerson('A');
      await addPerson('B');
      await alias('A', '小张');
      await alias('B', '小张');
      await rebuild(c);
      expect([(await pending()).single['id'], (await pending()).single['kind']], [id, 'person_choice']);
      await s.x('UPDATE person_aliases SET revoked_utc_ms=?', [s.now]);
      await rebuild(c);
      expect([(await pending()).single['id'], (await pending()).single['kind']], [id, 'new_person']);
    });

    test('清空投影后重建业务字段相同，pending 整行完全相同，不改人工层和认人来源', () async {
      await addPerson('P');
      await alias('P', '小李');
      const text = '小张和小李聊天。';
      final c = await publish(text, extraction(text, [person('a', '小张'), person('b', '小李')], [[mention('a'), mention('b')]]));
      await s.x("INSERT INTO pending_confirmations (id, kind, dedupe_key, card_id, payload_json, state, created_utc_ms) VALUES ('other', 'time', 'time:other', ?, '{}', 'open', ?)", [c, s.now]);
      // 结果行的 id 每次重建重新生成，因此比较业务字段；pending 的 id、payload、created_utc_ms 等整行必须完全相同。
      final beforeM = await mentions(), beforeS = await spans(), beforeP = await pending();
      final human = [await s.q('SELECT * FROM people'), await s.q('SELECT * FROM person_aliases'), await s.q('SELECT * FROM rejection_rules'), await s.q('SELECT * FROM card_person_overrides')];
      final source = await sourceRows();
      await s.x('DELETE FROM card_people WHERE card_id=?', [c]);
      await rebuild(c);
      await rebuild(c);
      expect(await mentions(), beforeM);
      expect(await spans(), beforeS);
      expect(await pending(), beforeP);
      expect([await s.q('SELECT * FROM people'), await s.q('SELECT * FROM person_aliases'), await s.q('SELECT * FROM rejection_rules'), await s.q('SELECT * FROM card_person_overrides')], human);
      expect(await sourceRows(), source);
    });

    test('发布后不编辑直接软删除，再重建不能重新打开 expired 待确认', () async {
      const text = '小张来了。';
      final c = await publish(text, extraction(text, [person('p', '小张')], [[mention('p')]]));
      await cmd.deleteCard(c);
      final before = await projectionRows(c);
      expect((await pending()).single['state'], 'expired');
      expect((await s.q('SELECT card_revision FROM card_people_state')).single['card_revision'], 1, reason: '来源还在，只是卡片删了');
      await rebuild(c);
      expect(await projectionRows(c), before);
    });

    test('软删除后不重新打开待确认，编辑后尚未发布保留旧投影', () async {
      const text = '小张来了。';
      final c = await publish(text, extraction(text, [person('p', '小张')], [[mention('p')]]));
      final before = await mentions();
      await cmd.editCard(c, '小张走了。', expectedRevision: 1);
      await rebuild(c);
      expect(await mentions(), before);
      await cmd.deleteCard(c);
      final closed = await pending();
      expect(closed.single['state'], 'expired');
      await rebuild(c);
      expect(await pending(), closed);
    });
  });
}
