import 'dart:convert';
import 'dart:io';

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
import 'package:zizhuan_core/legacy/extraction/src/pipeline/queue.dart';
import 'package:zizhuan_core/legacy/extraction/src/pipeline/runner.dart';
import 'package:zizhuan_core/infra/src/db/store.dart';
import 'package:zizhuan_core/legacy/extraction/src/projection/rebuild.dart';

import '../legacy/extraction/pipeline_test.dart' show FakeExtractor, fakeV3;
import 'package:zizhuan_core/assembly/assembly.dart';
import '../support/convert_check.dart';

Map person(String ref, String surface, [String descriptor = '']) => {'ref': ref, 'surface': surface, 'descriptor': descriptor};
Map mention(String ref, [String role = 'mentioned']) => {'person': ref, 'role': role};

Map extraction(String text, List<Map> people, List<List<Map>> mentions) {
  final raw = fakeV3(text);
  raw['people'] = people;
  final events = (raw['events'] as List).cast<Map>();
  for (var i = 0; i < events.length; i++) {
    events[i]['mentions'] = mentions[i];
  }
  return raw;
}

void main() {
  setUpAll(tzdata.initializeTimeZones);
  final schema = jsonDecode(File('../../../lab/model-contract/extract_v3.schema.json').readAsStringSync()) as Map;
  late AppDb db;
  late Store s;
  late FakeClock clock;
  late CardCommands cmd;
  late Runner runner;
  late FakeExtractor fx;

  setUp(() {
    db = assembledDb(NativeDatabase.memory());
    clock = FakeClock(DateTime.utc(2026, 11, 16, 12).millisecondsSinceEpoch);
    s = assembledStore(db, clock, newId: sequentialIds('n'));
    cmd = cardCommands(s);
    fx = FakeExtractor();
    runner = Runner(s, fx, schema);
  });
  tearDown(() => db.close());
  tearDown(() => checkPeopleConversion(s)); // 第 5 步对拍；后注册的先执行，在关库之前

  Future<String> publish(String text, Map raw) async {
    final c = await cmd.writeCard(text);
    fx.script.add((_) => (error: null, raw: raw));
    expect(await runner.runNext(), RunResult.done);
    return c;
  }

  /// 模拟旧版已完成的 S2：直接保存不含 spans 的 extract，绕过当前 prepareExtraction。
  Future<String> publishLegacy(String text, Map raw) async {
    for (final ev in (raw['events'] as List).cast<Map>()) {
      expect((ev['mentions'] as List).cast<Map>().every((m) => !m.containsKey('spans')), isTrue);
    }
    final c = await cmd.writeCard(text), queue = JobQueue(s);
    final job = (await queue.claim())!;
    expect(await queue.checkpoint(job, 'extract', raw), isTrue);
    final before = await s.q("SELECT * FROM run_outputs WHERE run_id=? AND stage='extract'", [job.runId]);
    expect(await runner.run(job), RunResult.done);
    expect(await s.q("SELECT * FROM run_outputs WHERE run_id=? AND stage='extract'", [job.runId]), before, reason: '兼容处理只过滤投影，原检查点不变');
    return c;
  }

  Future<void> reanalyze(String card, Map raw) async {
    await cmd.reanalyze(card);
    fx.script.add((_) => (error: null, raw: raw));
    expect(await runner.runNext(), RunResult.done);
  }

  Future<void> rebuild(String card) => s.tx(() => rebuildProjection(s, card));
  Future<Map> projectionRows(String card) async => {
    'events': await s.q('SELECT * FROM events WHERE card_id=? ORDER BY ordinal', [card]),
    'mentions': await s.q('SELECT m.id,m.evidence_key AS event_key,m.person_id,m.pending_key AS pending_person_key,m.role,m.surface,m.descriptor,m.source,m.selectors FROM card_people m JOIN events e ON e.event_key=m.evidence_key WHERE e.card_id=? ORDER BY m.id', [card]),
    'mention_spans': await s.q('SELECT a.* FROM (SELECT m0.id AS mention_id, j.value ->> 0 AS span_start, j.value ->> 1 AS span_end FROM card_people m0, json_each(m0.spans_json) j) a JOIN card_people m ON m.id=a.mention_id JOIN events e ON e.event_key=m.evidence_key WHERE e.card_id=? ORDER BY a.mention_id, a.span_start', [card]),
    'pending': await s.q('SELECT * FROM pending_confirmations WHERE card_id=? ORDER BY id', [card]),
    'current_run': await s.q('SELECT current_run_id, projection_revision FROM cards WHERE id=?', [card]),
  };
  Future<List<Row>> pending() => s.q('SELECT * FROM pending_confirmations ORDER BY rowid');
  Future<List<Row>> mentions() => s.q('SELECT e.ordinal, m.person_id, m.pending_key AS pending_person_key, m.role, m.surface, m.descriptor, m.source '
      'FROM card_people m JOIN events e ON e.event_key=m.evidence_key ORDER BY e.ordinal, m.surface, m.descriptor');
  Future<List<Row>> spans() => s.q('SELECT e.ordinal, a.span_start, a.span_end FROM (SELECT m0.id AS mention_id, j.value ->> 0 AS span_start, j.value ->> 1 AS span_end FROM card_people m0, json_each(m0.spans_json) j) a JOIN card_people m ON m.id=a.mention_id '
      'JOIN events e ON e.event_key=m.evidence_key ORDER BY e.ordinal, a.span_start');
  Future<Map> savedExtract() async => jsonDecode((await s.q("SELECT payload_json FROM run_outputs WHERE stage='extract' ORDER BY rowid DESC LIMIT 1")).single['payload_json'] as String) as Map;
  Future<List> dropped() async => jsonDecode((await s.q("SELECT dropped_items_json FROM run_outputs WHERE stage='extract' ORDER BY rowid DESC LIMIT 1")).single['dropped_items_json'] as String) as List;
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

  group('S2 与提及投影', () {
    test('含分隔符的不同写法/说明不再共用 pending key，两个提及和待确认都保留', () async {
      const text = 'A|B和A聊天。';
      final c = await publish(text, extraction(text, [person('p1', 'A|B', 'C'), person('p2', 'A', 'B|C')], [[mention('p1'), mention('p2')]]));
      final first = pendingPersonKey(c, 'A|B', 'C'), second = pendingPersonKey(c, 'A', 'B|C');
      expect(first, isNot(second));
      expect((await mentions()).map((m) => m['pending_person_key']).toSet(), {first, second});
      expect((await pending()).map((p) => p['dedupe_key']).toSet(), {'person:$first', 'person:$second'});
      expect((((await savedExtract())['events'] as List).single as Map)['mentions'], hasLength(2));
    });

    test('段内同名的全部位置入检查点和 mention_spans，位置为卡片绝对 UTF-16 下标', () async {
      const text = '开场。小张找小张，小张笑了。';
      await publish(text, extraction(text, [person('p', '小张')], [[], [mention('p')]]));
      expect(await spans(), [
        {'ordinal': 1, 'span_start': 3, 'span_end': 5},
        {'ordinal': 1, 'span_start': 6, 'span_end': 8},
        {'ordinal': 1, 'span_start': 9, 'span_end': 11},
      ]);
      final ev = ((await savedExtract())['events'] as List)[1] as Map;
      expect(((ev['mentions'] as List).single as Map)['spans'], [[0, 2], [3, 5], [6, 8]]);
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
      expect((((await savedExtract())['events'] as List).single as Map)['mentions'], hasLength(1));
      expect(await dropped(), contains(contains('duplicate semantic mention')));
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

    test('无效 ref、人名不在正文/所属段：单项丢弃并记录，其余事件仍发布', () async {
      const text = '小张来了。天气好。';
      await publish(text, extraction(text, [person('p', '小张'), person('absent', '小李')], [[mention('unknown'), mention('absent'), mention('p')], [mention('p')]]));
      expect(await mentions(), hasLength(1));
      final events = ((await savedExtract())['events'] as List).cast<Map>();
      expect(events[0]['mentions'], hasLength(1));
      expect(events[1]['mentions'], isEmpty);
      expect((await savedExtract())['people'], hasLength(1));
      expect(await dropped(), allOf(contains(contains('unknown')), contains(contains('小李')), contains(contains('segment'))));
    });

    test('我不建提及，代词不解析', () async {
      const text = '我和自己、他、她们、你们、小张聊天。';
      final names = ['我', '自己', '他', '她们', '你们', '小张'];
      await publish(text, extraction(text, [for (var i = 0; i < names.length; i++) person('p$i', names[i])], [[for (var i = 0; i < names.length; i++) mention('p$i')]]));
      expect((await mentions()).single['surface'], '小张');
      expect((await savedExtract())['people'], hasLength(1));
    });

    test('人名不得切在字素簇中间，合法表情人名使用 UTF-16 完整范围', () async {
      const text = '👨‍👩‍👧和😀来了。';
      await publish(text, extraction(text, [person('part', '👨'), person('whole', '😀')], [[mention('part'), mention('whole')]]));
      expect((await mentions()).single['surface'], '😀');
      expect((await spans()).single, {'ordinal': 0, 'span_start': 9, 'span_end': 11});
      expect(await dropped(), contains(contains('person ignored: part')));
    });

    test('跨段规范化写法同键，但每段保留实际 surface', () async {
      const text = 'Ａ来了。A走了。';
      await publish(text, extraction(text, [person('p1', 'Ａ'), person('p2', 'A')], [[mention('p1')], [mention('p2')]]));
      expect((await mentions()).map((m) => m['surface']), ['Ａ', 'A']);
      expect((await mentions()).map((m) => m['pending_person_key']).toSet(), hasLength(1));
      expect(await pending(), hasLength(1));
    });
  });

  group('无 spans 的旧 extract 检查点兼容', () {
    test('重建段内全部位置并转换为卡片绝对位置，不改写检查点', () async {
      const text = '开场。小张找小张，小张笑了。';
      await publishLegacy(text, extraction(text, [person('p', '小张')], [[], [mention('p')]]));
      expect(await spans(), [
        {'ordinal': 1, 'span_start': 3, 'span_end': 5},
        {'ordinal': 1, 'span_start': 6, 'span_end': 8},
        {'ordinal': 1, 'span_start': 9, 'span_end': 11},
      ]);
      expect(await mentions(), hasLength(1));
      expect(fx.calls, isEmpty);
    });

    test('规范化重复人物合并，参与优先且全部位置保留', () async {
      const text = 'Ａ找A。';
      await publishLegacy(text, extraction(text, [person('p1', 'Ａ', '同事'), person('p2', 'A', ' 同事 ')], [[mention('p1'), mention('p2', 'participant')]]));
      expect((await mentions()).single['role'], 'participant');
      expect(await spans(), [
        {'ordinal': 0, 'span_start': 0, 'span_end': 1},
        {'ordinal': 0, 'span_start': 2, 'span_end': 3},
      ]);
      expect(await pending(), hasLength(1));
    });

    test('空白等无效写法只从投影过滤，原检查点保留', () async {
      const text = '今天 天气好。　我和小张聊天。';
      final raw = extraction(text, [person('space', ' '), person('wide', '　'), person('empty', ''), person('self', '我'), person('absent', '小李'), person('valid', '小张')],
          [[mention('space'), mention('empty'), mention('absent'), mention('unknown')], [mention('wide'), mention('self'), mention('valid')]]);
      await publishLegacy(text, raw);
      expect((await mentions()).single['surface'], '小张');
      expect(await spans(), [{'ordinal': 1, 'span_start': 10, 'span_end': 12}]);
      expect(await pending(), hasLength(1));
      expect((jsonDecode((await pending()).single['payload_json'] as String) as Map)['alias_norm'], '小张');
      expect(await savedExtract(), raw);
    });

    test('旧输出中的两种写法最终绑定同一人，角色和全部位置合并', () async {
      await addPerson('P');
      await alias('P', '小张');
      await alias('P', '张哥');
      const text = '开场。小张找张哥。';
      await publishLegacy(text, extraction(text, [person('a', '小张'), person('b', '张哥')], [[], [mention('a'), mention('b', 'participant')]]));
      expect((await mentions()).single['person_id'], 'P');
      expect((await mentions()).single['role'], 'participant');
      expect(await spans(), [
        {'ordinal': 1, 'span_start': 3, 'span_end': 5},
        {'ordinal': 1, 'span_start': 6, 'span_end': 8},
      ]);
      expect(await pending(), isEmpty);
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
        'card_id': c, 'card_revision': 1, 'generation': 1,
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
      expect(await s.q('SELECT ordinal, person_id FROM events e JOIN card_people m ON e.event_key=m.evidence_key WHERE e.card_id=? ORDER BY ordinal', [c2]), [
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
      expect(fx.calls, hasLength(1));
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
      expect(fx.calls, hasLength(1));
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

    test('漏识别时绑定保留，之后重新出现仍生效', () async {
      await addPerson('P');
      const text = '小张来了。';
      final c = await publish(text, extraction(text, [], [[]]));
      await bind(c, pendingPersonKey(c, '小张', ''), 'P');
      final before = await s.q('SELECT * FROM card_person_overrides');
      await rebuild(c);
      expect(await s.q('SELECT * FROM card_person_overrides'), before);
      await reanalyze(c, extraction(text, [person('p', '小张')], [[mention('p')]]));
      expect((await mentions()).single['person_id'], 'P');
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
      expectedRebuildFailure = '人物合并链存在环';
      await expectLater(rebuild(c), throwsA(isA<StateError>().having((e) => e.message, 'message', contains('环'))));
      expect(await projectionRows(c), before);
    });

    test('发布事务中 S4 写完提及后抛错，旧投影、待确认和 current_run_id 全部回滚', () async {
      const text = '小张和小李聊天。';
      final raw = extraction(text, [person('a', '小张'), person('b', '小李')], [[mention('a'), mention('b')]]);
      final c = await publish(text, raw);
      final key = pendingPersonKey(c, '小李', '');
      await db.customStatement('''
        CREATE TRIGGER fail_s4_pending BEFORE UPDATE ON pending_confirmations
        WHEN NEW.dedupe_key='person:$key'
        BEGIN SELECT RAISE(ABORT, 'S4 pending update failed'); END
      ''');
      expectedRebuildFailure = 'S4 pending update failed';
      await cmd.reanalyze(c);
      final before = await projectionRows(c);
      fx.script.add((_) => (error: null, raw: raw));
      expect(await runner.runNext(), RunResult.retry);
      expect(await projectionRows(c), before, reason: 'events / mentions / mention_spans / pending / current_run_id 均恢复');
      final job = (await s.q("SELECT * FROM processing_jobs WHERE kind='analyze_card' ORDER BY rowid DESC LIMIT 1")).single;
      expect(job, allOf(containsPair('state', 'retry_wait'), containsPair('last_error_class', 'publish_failed'), containsPair('lease_token', null)));
      final run = (await s.q('SELECT outcome, finished_utc_ms FROM analysis_runs WHERE id=?', [job['run_id']])).single;
      expect(run, {'outcome': null, 'finished_utc_ms': null});
      expect(await s.q('SELECT stage FROM run_outputs WHERE run_id=? ORDER BY rowid', [job['run_id']]), [{'stage': 'extract'}, {'stage': 'time'}]);
      expect(await s.q('SELECT outcome FROM analysis_runs WHERE id=(SELECT current_run_id FROM cards WHERE id=?)', [c]), [{'outcome': 'done'}]);
    });
  });

  group('06 §6.4 状态机', () {
    test('open 更新 payload/revision/generation，编辑后 key、ID、created 不变', () async {
      const old = '小张来了。', next = '今天小张来了。';
      final c = await publish(old, extraction(old, [person('p', '小张')], [[mention('p')]]));
      final first = (await pending()).single;
      clock.advance(const Duration(seconds: 5));
      await cmd.editCard(c, next, expectedRevision: 1);
      fx.script.add((_) => (error: null, raw: extraction(next, [person('p', '小张')], [[mention('p')]])));
      expect(await runner.runNext(), RunResult.done);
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
        fx.script.add((_) => (error: null, raw: extraction(next, [person('p', '小张')], [[mention('p')]])));
        expect(await runner.runNext(), RunResult.done);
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
      fx.script.add((_) => (error: null, raw: extraction(next, [person('b', '小李')], [[mention('b')]])));
      expect(await runner.runNext(), RunResult.done);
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

    test('清空投影后重建业务字段相同，pending 整行完全相同，不改人工层/识别层', () async {
      await addPerson('P');
      await alias('P', '小李');
      const text = '小张和小李聊天。';
      final c = await publish(text, extraction(text, [person('a', '小张'), person('b', '小李')], [[mention('a'), mention('b')]]));
      await s.x("INSERT INTO pending_confirmations (id, kind, dedupe_key, card_id, payload_json, state, created_utc_ms) VALUES ('other', 'time', 'time:other', ?, '{}', 'open', ?)", [c, s.now]);
      // mentions.id 每次重建重新生成，因此 mentions/spans 比较业务字段；pending 的 id、payload、created_utc_ms 等整行必须完全相同。
      final beforeM = await mentions(), beforeS = await spans(), beforeP = await pending();
      final human = [await s.q('SELECT * FROM people'), await s.q('SELECT * FROM person_aliases'), await s.q('SELECT * FROM rejection_rules'), await s.q('SELECT * FROM card_person_overrides')];
      final analysis = await s.q('SELECT * FROM run_outputs');
      await s.x('DELETE FROM events WHERE card_id=?', [c]);
      await rebuild(c);
      await rebuild(c);
      expect(await mentions(), beforeM);
      expect(await spans(), beforeS);
      expect(await pending(), beforeP);
      expect([await s.q('SELECT * FROM people'), await s.q('SELECT * FROM person_aliases'), await s.q('SELECT * FROM rejection_rules'), await s.q('SELECT * FROM card_person_overrides')], human);
      expect(await s.q('SELECT * FROM run_outputs'), analysis);
      expect(fx.calls, hasLength(1));
    });

    test('发布后不编辑直接软删除，再重建不能重新打开 expired 待确认', () async {
      const text = '小张来了。';
      final c = await publish(text, extraction(text, [person('p', '小张')], [[mention('p')]]));
      await cmd.deleteCard(c);
      final before = await projectionRows(c);
      expect((await pending()).single['state'], 'expired');
      expect(await s.q('SELECT c.revision, r.card_revision FROM cards c JOIN analysis_runs r ON r.id=c.current_run_id WHERE c.id=?', [c]), [{'revision': 1, 'card_revision': 1}]);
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
