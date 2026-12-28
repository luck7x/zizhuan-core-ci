// 名字校对（docs/autobiography-plan.md §7.1）：听错的名字改进正文、原话留着；拿不准的先问；旧卡片只提议；跟着正文走的东西一起搬过去。
// 模型是假的，正文和人物全部虚构。
import 'package:drift/native.dart';
import 'package:test/test.dart';
import 'package:timezone/data/latest.dart' as tzdata;
import 'package:zizhuan_core/assembly/assembly.dart';
import 'package:zizhuan_core/base/src/clock.dart';
import 'package:zizhuan_core/base/src/ids.dart';
import 'package:zizhuan_core/cards/src/cards.dart';
import 'package:zizhuan_core/infra/src/commands/command_log.dart';
import 'package:zizhuan_core/infra/src/db/database.dart';
import 'package:zizhuan_core/infra/src/db/store.dart';
import 'package:zizhuan_core/infra/src/jobs/job_queue.dart';
import 'package:zizhuan_core/people/src/commands/people.dart';
import 'package:zizhuan_core/people/src/commands/person_merge.dart';
import 'package:zizhuan_core/people/src/domain/identity.dart';
import 'package:zizhuan_core/people/src/domain/sounds_like.dart';
import 'package:zizhuan_core/people/src/knowledge/upgrade.dart';
import 'package:zizhuan_core/people/src/people_card_collaborator.dart' show recognizeCardPeople;
import 'package:zizhuan_core/people/src/projection/card_people_source.dart';
import 'package:zizhuan_core/people/src/proof/card_fixes.dart';
import 'package:zizhuan_core/people/src/proof/proof_commands.dart';
import 'package:zizhuan_core/search/src/search.dart';

import 'day_people_runner_test.dart' show FakePeople;

/// 模型给的一条：[person] 是档案编号（空 = 新人物），[should] 是该写的字（空 = 没听错）。
Map hear(String name, {String person = '', String should = '', String sure = 'certain', String note = ''}) => {
      'name': name, 'kind': person.isEmpty ? 'new' : 'known', 'person': person, 'note': note, 'role': 'with',
      'heard_wrong': should.isNotEmpty, 'should_be': should, 'sure': sure,
    };

void main() {
  setUpAll(tzdata.initializeTimeZones);
  late AppDb db;
  late Store s;
  late FakeClock clock;
  late CardCommands cards;
  late PeopleCommands people;
  late FakePeople model;

  setUp(() {
    db = assembledDb(NativeDatabase.memory());
    clock = FakeClock(DateTime.utc(2026, 12, 27, 1).millisecondsSinceEpoch); // 上海 09:00
    s = assembledStore(db, clock, newId: sequentialIds('np'));
    cards = cardCommands(s);
    people = peopleCommands(s);
    model = FakePeople();
  });
  tearDown(() => db.close());

  /// 建一个确认过的人（按建的先后编号 P1、P2……）；[confirmed] 是以前点"是已有的人"时记下的别名。
  Future<String> person(String name, {List<String> confirmed = const []}) async {
    final id = s.newId();
    clock.ms += 1;
    await s.x('INSERT INTO people (id, display_name, palette_id, confirmed_utc_ms) VALUES (?, ?, 0, ?)', [id, name, s.now]);
    for (final a in confirmed) {
      await s.x("INSERT INTO person_aliases (id, person_id, alias, alias_norm, source, created_utc_ms) VALUES (?, ?, ?, ?, 'confirm', ?)",
          [s.newId(), id, a, normalizePersonText(a), s.now]);
    }
    return id;
  }

  /// 认这一天要认的卡：每张卡给一组条目（按记录时间的先后）。
  Future<void> recognize(List<List<Map>> answers) async {
    clock.ms += 60000;
    model.replies.add((ids) => {'cards': [for (final (i, id) in ids.indexed) {'card': id, 'people': answers[i]}]});
    expect(await dayPeopleRunner(s, model).runNext(), JobRunResult.done);
  }

  Future<Row> card(String id) async => (await s.q('SELECT * FROM cards WHERE id=?', [id])).single;
  Future<List<String>> fixes(String id) async =>
      [for (final f in (await readCardFixes(s, [id]))[id] ?? const <CardFix>[]) '${f.state} ${f.start}-${f.end} ${f.heard}→${f.written}'];
  Future<List<Object?>> who(String id) async =>
      [for (final r in await s.q('SELECT person_id, surface, role, source, spans_json FROM card_people WHERE card_id=? ORDER BY rowid', [id])) r.values.toList()];

  test('听起来一不一样；是听错的，不是外号或简称', () {
    expect([for (final (a, b) in const [('陈也', '程野'), ('周行', '周航'), ('周杭', '周航'), ('糖梨', '唐梨'), ('苏依宁', '苏以宁'), ('佳妍', '嘉言')]) soundsSame(a, b)], everyElement(isTrue));
    expect([for (final (a, b) in const [('程野', '程野'), ('程哥', '程野'), ('何凌川', '贺临川'), ('申', '沈')]) soundsSame(a, b)], [false, false, true, false]);
    expect([for (final n in const ['姜云', '姜颖', '江玉莹']) misheardOf(n, '姜玉莹')], everyElement(isTrue), reason: '连读成一个字、漏掉一个字、同音');
    expect([for (final n in const ['玉莹', '姜莹', '姜姐', '小姜', '老姜', '姜玉莹']) misheardOf(n, '姜玉莹')], everyElement(isFalse));
  });

  test('听错的名字改进正文：原话留着，新版本，不重新认人，位置和人都对；两种写法都搜得到', () async {
    final cheng = await person('程野'), he = await person('贺临川');
    const said = '陈野何凌川都来了，陈野说招牌歪了。', right = '程野贺临川都来了，程野说招牌歪了。';
    final id = await cards.writeCard(said), before = await card(id);
    await recognize([[hear('陈野', person: 'P1', should: '程野', note: '读音像（P1），招牌是档案里 P1 程野定的'), hear('何凌川', person: 'P2', should: '贺临川', sure: 'likely')]]);
    final now = await card(id);
    expect([now['content'], now['revision'], now['heard'], now['heard_revision'], now['updated_utc_ms']], [right, 2, said, 1, before['updated_utc_ms']]);
    expect(await fixes(id), ['applied 0-2 陈野→程野', 'applied 2-5 何凌川→贺临川', 'applied 9-11 陈野→程野']);
    expect((await readCardFixes(s, [id]))[id]!.first.reason, '读音像，招牌是档案里程野定的', reason: '编号是给模型用的，不给用户看');
    expect(await who(id), [[cheng, '程野', 'participant', 'ai', '[[0,2],[9,11]]'], [he, '贺临川', 'participant', 'ai', '[[2,5]]']]);
    expect(await s.q('SELECT person_id, heard, times FROM heard_forms ORDER BY heard'),
        [{'person_id': he, 'heard': '何凌川', 'times': 1}, {'person_id': cheng, 'heard': '陈野', 'times': 1}]);
    expect(await dayPeopleRunner(s, model).runNext(), isNull, reason: '改字不算用户编辑，不再认一遍');
    expect(await s.q("SELECT 1 FROM settings WHERE name='day_dirty:2026-12-27' AND value_json>=?", ['${s.now}']), hasLength(1), reason: '全天整理按新的字重做');
    for (final q in ['陈野', '程野']) {
      expect([for (final h in await searchIndex(s, q, kinds: {'card'})) h.id], [id], reason: q);
    }

    // 编辑面板一直开着（拿的是第 1 版）：照样能存，以用户的字为准；再拿旧版本来就不行了
    await cards.editCard(id, '陈野来过。', expectedRevision: 1);
    expect([(await card(id))['heard'], await fixes(id)], [null, isEmpty]);
    await expectLater(cards.editCard(id, '又改', expectedRevision: 2), throwsA(isA<CommandRejected>()));
  });

  test('先问、不动正文：说不准的；写的正好是另一个人的名字；AI 当成新人物但和一个人同音。编出来的写法不用', () async {
    await person('程野');
    await person('陈烨');
    final unsure = await cards.writeCard('晨夜来电话。'), other = await cards.writeCard('陈烨来了。'), fresh = await cards.writeCard('陈也借了把梯子。');
    final made = await cards.writeCard('大成请客。');
    await person('苏以宁');
    final part = await cards.writeCard('去苏宁买了个冰箱。');
    await recognize([
      [hear('晨夜', person: 'P1', should: '程野', sure: 'unsure')],
      [hear('陈烨', person: 'P1', should: '程野')],
      [hear('陈也', note: '借梯子的人')],
      [hear('大成', person: 'P1', should: '大程')],
      [hear('苏宁', person: 'P3', should: '苏以宁')],
    ]);
    expect([await fixes(unsure), await fixes(other), await fixes(fresh), await fixes(made), await fixes(part)],
        [['asked 0-2 晨夜→程野'], ['asked 0-2 陈烨→程野'], isEmpty, isEmpty, ['asked 1-3 苏宁→苏以宁']], reason: '"陈也"和两个人都同音：不猜');
    expect([for (final id in [unsure, other, fresh, made]) (await card(id))['revision']], [1, 1, 1, 1]);
  });

  test('叫法不是听错：不动；只标了名、漏了姓的，连姓一起改', () async {
    final shen = await person('沈牧之'), meng = await person('孟书遥');
    final a = await cards.writeCard('老沈毙了我两个选题。'), b = await cards.writeCard('梦书瑶打电话来，书瑶问我们租不租。');
    await recognize([
      [hear('老沈', person: 'P1', should: '沈牧之')],
      [hear('书瑶', person: 'P2', should: '孟书遥')],
    ]);
    expect([(await card(a))['content'], await fixes(a), (await who(a)).single], ['老沈毙了我两个选题。', isEmpty, [shen, '老沈', 'participant', 'ai', '[[0,2]]']]);
    expect((await card(b))['content'], '孟书遥打电话来，书遥问我们租不租。');
    expect({for (final r in await who(b)) (r as List).first}, {meng});
  });

  test('只有一个人同音的新人物：问是不是 TA；改回去过的写法不再改也不再问，编辑以后也一样', () async {
    final cheng = await person('程野');
    final a = await cards.writeCard('陈也借了把梯子。'), b = await cards.writeCard('陈野来了。');
    await insertCardFix(s, cardId: b, revision: 1, at: (0, 2), heard: '陈野', written: '程野', kind: 'name', personId: cheng, sure: 'certain', reason: '', state: 'reverted');
    await cards.editCard(b, '今天陈野来了。', expectedRevision: 1);
    await recognize([[hear('陈也')], [hear('陈野', person: 'P1', should: '程野')]]);
    expect([await fixes(a), await fixes(b), (await card(b))['content']], [['asked 0-2 陈也→程野'], ['reverted 2-4 陈野→程野'], '今天陈野来了。']);
  });

  test('旧卡片：升级后重读一遍，只提议、不动正文；之后你编辑过的照常改', () async {
    await person('程野');
    final a = await cards.writeCard('陈野来了。'), b = await cards.writeCard('陈野走了。');
    clock.ms += 1000;
    await upgradeNameProof(s);
    final since = clock.ms;
    clock.ms += 1000;
    await upgradeNameProof(s);
    expect([for (final id in [a, b]) (await cardPeopleState(s, id))!['generation']], [2, 2], reason: '只做一次');
    await cards.editCard(b, '陈野先走了。', expectedRevision: 1);
    await recognize([[hear('陈野', person: 'P1', should: '程野')], [hear('陈野', person: 'P1', should: '程野')]]);
    expect([await fixes(a), (await card(a))['content']], [['proposed 0-2 陈野→程野'], '陈野来了。']);
    expect([await fixes(b), (await card(b))['content']], [['applied 0-2 陈野→程野'], '程野先走了。']);
    expect(since, lessThan(clock.ms));
  });

  test('以前点过"是已有的人"的：听错的写法从"也叫"挪到"听错过"；你在这张卡上定过的人和角色跟着新写法走', () async {
    final cheng = await person('程野'), id = await cards.writeCard('下午陈野来店里。');
    await recognize([[hear('陈野', note: '来店里的人')]]);
    final p = (await s.q("SELECT id, generation FROM pending_confirmations WHERE state='open'")).single;
    final confirmed = await people.confirmPerson(p['id'] as String, ExistingPerson(cheng), generation: p['generation'] as int);
    await s.x("UPDATE person_aliases SET source='confirm'"); // 0.7 之前是这样记的
    final source = (await currentCardPeople(s, await card(id)))!;
    await personCorrections(s).overrideMention(id, [(eventKey: source.content.evidenceKeys.single, selector: 'alias:陈野')], role: 'mentioned', expected: source.version);

    await recognizeCardPeople(s, id);
    await recognize([[hear('陈野', person: 'P1', should: '程野', note: '读音像')]]);
    expect(model.requests.last.first['content'], allOf(contains('P1 程野｜听错过：陈野'), isNot(contains('也叫：陈野'))));
    expect([(await card(id))['content'], await who(id)], ['下午程野来店里。', [[cheng, '程野', 'mentioned', 'user', '[[2,4]]']]]);
    expect(await s.q("SELECT 1 FROM card_person_overrides WHERE remap_state='needs_review'"), isEmpty);

    // 再认一遍，说明又变了：还是你定的那个人
    await recognizeCardPeople(s, id);
    await recognize([[hear('程野', person: 'P1', note: '开店的朋友')]]);
    expect(await who(id), [[cheng, '程野', 'mentioned', 'user', '[[2,4]]']]);
    expect(await fixes(id), ['applied 2-4 陈野→程野'], reason: '重新认人之后，改过的标记还在');

    // 校对不算你改过这张卡：之前的确认照样能撤销
    await undoCommands(s).undo(confirmed.commandId, includeLater: true);
    expect((await s.q('SELECT 1 FROM person_aliases WHERE revoked_utc_ms IS NULL')), isEmpty);
  });

  group('用户的决定', () {
    late ProofCommands proof;
    setUp(() => proof = proofCommands(s));
    Future<String> fixId(String card) async => (await readCardFixes(s, [card]))[card]!.first.id;
    Future<List<Object?>> heard() async => [for (final r in await s.q('SELECT person_id, heard, times FROM heard_forms ORDER BY heard')) r.values.toList()];
    Future<List<String>> open() async => [
          for (final r in await s.q("SELECT json_extract(payload_json, '\$.alias') AS a FROM pending_confirmations WHERE state='open' ORDER BY rowid")) r['a'] as String,
        ];

    test('改回去：这张卡里同一个写法一起换回来，不再算那个人，再认也不改；撤销就又改好', () async {
      final cheng = await person('程野'), id = await cards.writeCard('陈野来了，陈野又走了。');
      await recognize([[hear('陈野', person: 'P1', should: '程野')]]);
      final command = await proof.revert([await fixId(id)]);
      expect([(await card(id))['content'], (await card(id))['heard'], await fixes(id), await heard()],
          ['陈野来了，陈野又走了。', null, ['reverted 0-2 陈野→程野', 'reverted 5-7 陈野→程野'], isEmpty]);
      expect([(await who(id)).single, await open()], [[null, '陈野', 'participant', 'ai', '[[0,2],[5,7]]'], ['陈野']], reason: '那就是另一个人：问是谁');
      await undoCommands(s).undo(command);
      expect([(await card(id))['content'], await fixes(id), await heard(), await open()],
          ['程野来了，程野又走了。', ['applied 0-2 陈野→程野', 'applied 5-7 陈野→程野'], [[cheng, '陈野', 1]], isEmpty]);

      await proof.revert([await fixId(id)]);
      await recognizeCardPeople(s, id);
      await recognize([[hear('陈野', person: 'P1', should: '程野')]]);
      expect([(await card(id))['content'], (await who(id)).single], ['陈野来了，陈野又走了。', [null, '陈野', 'participant', 'ai', '[[0,2],[5,7]]']]);
    });

    test('问你的：点"是"就改；其实是别人就写成那个人的名字', () async {
      final cheng = await person('程野'), id = await cards.writeCard('晨夜来电话。');
      await recognize([[hear('晨夜', person: 'P1', should: '程野', sure: 'unsure')]]);
      await proof.accept([await fixId(id)]);
      expect([(await card(id))['content'], (await who(id)).single], ['程野来电话。', [cheng, '程野', 'participant', 'ai', '[[0,2]]']]);
      final chen = await person('陈建烨');
      final command = await proof.reassign(await fixId(id), chen);
      expect([(await card(id))['content'], (await who(id)).single, await heard()], ['陈建烨来电话。', [chen, '陈建烨', 'participant', 'ai', '[[0,3]]'], [[chen, '晨夜', 1]]]);
      await undoCommands(s).undo(command);
      expect([(await card(id))['content'], (await who(id)).single, await heard()], ['程野来电话。', [cheng, '程野', 'participant', 'ai', '[[0,2]]'], [[cheng, '晨夜', 1]]]);
    });

    test('旧卡片一次改好：很多张一个命令，撤销一起换回去；期间你编辑过的那张不动', () async {
      final cheng = await person('程野');
      final ids = [for (final t in ['陈野来了。', '陈野走了。', '陈野笑了。']) await cards.writeCard(t)];
      clock.ms += 1000;
      await upgradeNameProof(s);
      await recognize([for (final _ in ids) [hear('陈野', person: 'P1', should: '程野')]]);
      final all = await readCardFixes(s, ids);
      final command = await proof.accept([for (final id in ids) all[id]!.single.id]);
      expect([for (final id in ids) (await card(id))['content']], ['程野来了。', '程野走了。', '程野笑了。']);
      await cards.editCard(ids.last, '程野笑了一下。', expectedRevision: 2);
      await undoCommands(s).undo(command);
      expect([for (final id in ids) (await card(id))['content']], ['陈野来了。', '陈野走了。', '程野笑了一下。']);
      expect([for (final id in ids) await fixes(id)], [['proposed 0-2 陈野→程野'], ['proposed 0-2 陈野→程野'], isEmpty]);
      expect([(await who(ids.first)).single, await open()], [[cheng, '陈野', 'participant', 'ai', '[[0,2]]'], isEmpty], reason: '还是原来认出的那个人，不冒出一堆新人物');
    });

    test('确认新人物时改名字：正文、别的卡里同样的写法一起改，听错的写法不记成别名；撤销全部还原', () async {
      final a = await cards.writeCard('陈也借了把梯子。'), b = await cards.writeCard('下午陈也还了梯子。');
      await recognize([[hear('陈也', note: '借梯子的人')], [hear('陈也')]]);
      final p = (await s.q("SELECT id, generation FROM pending_confirmations WHERE card_id=? AND state='open'", [a])).single;
      final r = await people.confirmPerson(p['id'] as String, const NewPerson(name: '程野'), generation: p['generation'] as int, written: '程野');
      expect([for (final id in [a, b]) (await card(id))['content']], ['程野借了把梯子。', '下午程野还了梯子。']);
      expect([await who(a), await who(b)], [[[r.personId, '程野', 'participant', 'user', '[[0,2]]']], [[r.personId, '程野', 'participant', 'ai', '[[2,4]]']]]);
      expect([await s.q('SELECT alias FROM person_aliases'), await heard(), await open()], [[{'alias': '程野'}], [[r.personId, '陈也', 2]], isEmpty]);

      await undoCommands(s).undo(r.commandId);
      expect([for (final id in [a, b]) (await card(id))['content']], ['陈也借了把梯子。', '下午陈也还了梯子。']);
      expect([await s.q('SELECT 1 FROM card_fixes'), await s.q('SELECT 1 FROM people WHERE archived_utc_ms IS NULL'), await open()], [isEmpty, isEmpty, ['陈也', '陈也']]);
    });

    test('合并同一个人的两份人物：资料和正文都并过去，重复的不搬；撤销全部还原', () async {
      final a = await cards.writeCard('陈也借了把梯子。'), b = await cards.writeCard('程野来画招牌。');
      await recognize([[hear('陈也')], [hear('程野')]]);
      final ids = <String>[];
      for (final p in await s.q("SELECT id, generation FROM pending_confirmations WHERE state='open' ORDER BY rowid")) {
        ids.add((await people.confirmPerson(p['id'] as String, const NewPerson(), generation: p['generation'] as int)).personId!);
      }
      final [wrong, right] = ids;
      await s.x("INSERT INTO people (id, display_name, palette_id, confirmed_utc_ms) VALUES ('z', '唐梨', 0, 1)");
      await people.setFieldValues(wrong, '性别', ['男']);
      await people.setFieldValues(right, '关系', ['高中同学']);
      await people.setFieldValues(wrong, '关系', ['同学']);
      for (final (i, id) in ids.indexed) {
        await s.x("INSERT INTO user_relations (relation_key, a_person_id, b_person_id, kind, directed, period, state, created_utc_ms) VALUES (?, ?, ?, 'friend', 0, 'current', 'active', 1)",
            ['r$i', id.compareTo('z') < 0 ? id : 'z', id.compareTo('z') < 0 ? 'z' : id]);
      }
      await s.x("INSERT INTO person_notes (id, person_id, text, created_utc_ms) VALUES ('n1', ?, '说到做到', 1)", [wrong]);
      Future<Object?> everything() async => [
            for (final t in ['person_fields', 'person_notes', 'person_aliases', 'user_relations'])
              [for (final r in await s.q('SELECT * FROM $t ORDER BY rowid')) {...r}..removeWhere((k, _) => k.startsWith('revoked') && k != 'revoked_utc_ms')],
            for (final id in [a, b]) [(await card(id))['content'], await who(id)],
            await s.q('SELECT id, merged_into FROM people ORDER BY rowid'), await heard(),
          ];
      final before = await everything();
      expect(await readSamePeople(s), [(keep: wrong, keepName: '陈也', other: right, otherName: '程野')]);

      final command = await personMergeCommands(s).mergePeople(wrong, right);
      expect([(await card(a))['content'], [for (final r in await who(a)) (r as List).take(2)], await heard()], ['程野借了把梯子。', [[right, '程野']], [[right, '陈也', 1]]]);
      expect([for (final f in await readPersonFields(s, right)) (f.label, f.value)], unorderedEquals([('关系', '高中同学'), ('性别', '男')]));
      expect(await s.q('SELECT person_id FROM person_notes'), [{'person_id': right}]);
      expect(await s.q("SELECT relation_key FROM user_relations WHERE state='active'"), hasLength(1), reason: '和唐梨的关系两份一样，只留一份');
      expect(await readSamePeople(s), isEmpty);

      await undoCommands(s).undo(command);
      expect(await everything(), before);
      await personMergeCommands(s).notSame(right, wrong);
      expect(await readSamePeople(s), isEmpty);
    });

    test('人物改名：旧名字是听错写成的，正文一起改；撤销一起还原。换个不像的名字不动正文', () async {
      final id = await cards.writeCard('陈也借了把梯子。');
      await recognize([[hear('陈也')]]);
      final p = (await s.q("SELECT id, generation FROM pending_confirmations WHERE state='open'")).single;
      final who = (await people.confirmPerson(p['id'] as String, const NewPerson(), generation: p['generation'] as int)).personId!;
      final command = await people.editPerson(who, name: '程野');
      expect((await card(id))['content'], '程野借了把梯子。');
      await undoCommands(s).undo(command);
      expect([(await card(id))['content'], (await s.q('SELECT display_name FROM people')).single['display_name']], ['陈也借了把梯子。', '陈也']);
      await people.editPerson(who, name: '小胖');
      expect((await card(id))['content'], '陈也借了把梯子。');
    });

    test('"TA 也叫这个"：是真的别名，以后不改', () async {
      final cheng = await person('程野'), id = await cards.writeCard('陈也来了。');
      await recognize([[hear('陈也')]]);
      final p = (await s.q("SELECT id, generation FROM pending_confirmations WHERE state='open'")).single;
      await people.confirmPerson(p['id'] as String, ExistingPerson(cheng), generation: p['generation'] as int);
      await cards.writeCard('陈也走了。');
      await recognize([[hear('陈也', person: 'P1')]]);
      expect(model.requests.last.first['content'], contains('P1 程野｜也叫：陈也'));
      expect(await s.q("SELECT 1 FROM card_fixes WHERE state='applied'"), isEmpty);
      expect((await card(id))['content'], '陈也来了。');
    });
  });

  test('改记录时间：正文没变，标记跟到新版本', () async {
    await person('程野');
    final id = await cards.writeCard('陈野来了。');
    await recognize([[hear('陈野', person: 'P1', should: '程野')]]);
    await cards.editInputTime(id, clock.ms - 3600000, expectedRevision: 2);
    final now = await card(id);
    expect([now['revision'], now['heard'], await fixes(id)], [3, '陈野来了。', ['applied 0-2 陈野→程野']]);
  });

  test('改回和原话一样：原话清空；图片带到新版本', () async {
    final id = await cards.writeCard('陈野来了。');
    expect(await cards.proofText(id, '程野来了。', expectedRevision: 1), 2);
    expect(await cards.proofText(id, '陈野来了。', expectedRevision: 2), 3);
    expect([(await card(id))['heard'], (await card(id))['heard_revision']], [null, 1], reason: '还记着用户存的是第 1 版：拿着它编辑、撤销都不算冲突');
    await expectLater(cards.proofText(id, '程野来了。', expectedRevision: 2), throwsA(isA<CommandRejected>()));
  });
}
