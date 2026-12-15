// 人物知识层（docs/person-knowledge-plan.md）：人物档案；按天抽关系证据（v2：带档案、一张卡一个人也算、"我"记作 ME、分类与指代判断，
// 要等那一天认完人，发布时内容相同的留原 id、其余整批替换、用户划掉的不写回；内容不变不重抽；那一天没有认出已知的人就清掉）；
// 校验（card 漏了用原文找、两端、枚举、原文）；按对核对（输入、代码执行的规则、指纹、证据没了删结论、还在抽证据先不排）；
// 关系网只用核对后的结论（合并的人归到一起，"我"单独放）；"不对"划掉证据并删结论，可以撤销。全部虚构。
import 'dart:convert';
import 'dart:io';

import 'package:drift/native.dart';
import 'package:test/test.dart';
import 'package:timezone/data/latest.dart' as tzdata;
import 'package:zizhuan_core/assembly/assembly.dart';
import 'package:zizhuan_core/base/src/clock.dart';
import 'package:zizhuan_core/base/src/ids.dart';
import 'package:zizhuan_core/cards/src/cards.dart';
import 'package:zizhuan_core/infra/src/ai/model_call.dart';
import 'package:zizhuan_core/infra/src/db/database.dart';
import 'package:zizhuan_core/infra/src/db/store.dart';
import 'package:zizhuan_core/infra/src/jobs/job_queue.dart';
import 'package:zizhuan_core/people/src/ai/person_network_assets.dart';
import 'package:zizhuan_core/people/src/knowledge/archive.dart';
import 'package:zizhuan_core/people/src/network/person_network.dart';
import 'package:zizhuan_core/people/src/network/reconcile_input.dart';
import 'package:zizhuan_core/people/src/network/reconcile_runner.dart';
import 'package:zizhuan_core/people/src/network/relations_check.dart';
import 'package:zizhuan_core/people/src/network/relations_input.dart';
import 'package:zizhuan_core/people/src/network/relations_jobs.dart';
import 'package:zizhuan_core/people/src/network/relations_runner.dart';
import 'package:zizhuan_core/people/src/portrait/portrait_read.dart' show revokeBelief, undoBeliefRevocation;
import 'package:zizhuan_core/undo/src/undo.dart';

import '../support/fake_task_model.dart';
import '../support/people_source.dart' show markObserved;

Map<String, Object?> ev(String card, String a, String b, String quote,
        {String kind = 'interaction', String category = 'none', String label = '一起吃饭', String polarity = 'positive', bool directed = false,
        String resolve = ''}) =>
    {'card': card, 'a': a, 'b': b, 'kind': kind, 'category': category, 'label': label, 'directed': directed, 'polarity': polarity, 'quote': quote,
      'resolve': resolve};

ModelReply evidence(List<Object?> l) => (error: null, raw: {'evidence': l});

ModelReply verdict(String label, {String category = 'friend', String basis = 'stated', String status = 'current', String confidence = 'medium',
        List<String> supported = const ['e1'], List<Map<String, String>> rejected = const [], String conflict = '', String summary = '结论'}) =>
    (error: null, raw: {
      'relation': {'label': label, 'category': category, 'basis': basis, 'status': status, 'confidence': confidence},
      'supported': supported, 'rejected': rejected, 'user_conflict': conflict, 'summary': summary,
    });

void main() {
  setUpAll(tzdata.initializeTimeZones);
  late AppDb db;
  late Store s;
  late CardCommands cards;
  late FakeTaskModel fake, recFake;
  late DayRelationsRunner runner;
  late RelationReconcileRunner rec;
  var n = 0;

  setUp(() async {
    db = assembledDb(NativeDatabase.memory());
    s = assembledStore(db, FakeClock(DateTime.utc(2026, 11, 28, 1, 30).millisecondsSinceEpoch), newId: sequentialIds('r')); // 上海 09:30
    cards = cardCommands(s);
    fake = FakeTaskModel();
    recFake = FakeTaskModel('rec-model');
    runner = DayRelationsRunner(s, fake);
    rec = RelationReconcileRunner(s, recFake);
    // 档案编号按确认先后：P1 小张、P2 老王、P3 妈妈、P4 小李、P5 张同学
    await s.x("INSERT INTO people (id, display_name, palette_id, is_self, confirmed_utc_ms) VALUES ('me','我',0,1,1), ('pa','小张',1,0,1), "
        "('pb','老王',2,0,2), ('pc','妈妈',3,0,3), ('pd','小李',4,0,4), ('pa2','张同学',5,0,5)");
    n = 0;
  });
  tearDown(() => db.close());

  /// 写一张已经认过人的卡：[people] 人物 id → 在场 / 提到；[minute]：上海 09:mm（同一天里排先后）。
  Future<String> card(String text, Map<String, String> people, {int minute = 0, int? at}) async {
    final c = await cards.writeCard(text, autoAnalyze: false, inputUtcMs: at ?? DateTime.utc(2026, 11, 28, 1, minute).millisecondsSinceEpoch);
    await markObserved(s, c);
    for (final MapEntry(:key, :value) in people.entries) {
      await s.x("INSERT INTO card_people (id,card_id,card_revision,observation_id,segment,person_id,role,surface,source) VALUES (?,?,1,'obs',0,?,?,?,'ai')",
          ['m${++n}', c, key, value, key]);
    }
    return c;
  }

  Future<String> date(String c) async => (await s.q('SELECT record_date FROM cards WHERE id=?', [c])).single['record_date'] as String;
  Future<List<Row>> rel() => s.q('SELECT card_id, a_person_id, b_person_id, type, category, label, resolve, revoked_utc_ms FROM ai_relations ORDER BY rowid');
  Future<Map<String, String>> evIds() async => {for (final r in await s.q('SELECT id, label FROM ai_relations')) r['label'] as String: r['id'] as String};
  Future<Map<String, Row>> beliefs() async => {for (final r in await s.q('SELECT * FROM relation_beliefs')) r['pair_key'] as String: r};
  Future<void> drain(RelationReconcileRunner r) async {
    while (await r.runNext() != null) {}
  }

  const p = 'participant', m = 'mentioned';

  test('随包的提示词与 schema 和 lab/model-contract 逐字一致（改了来源要重新运行 tools/gen_person_network_assets.py）', () {
    String read(String f) => File('../../../lab/model-contract/$f').readAsStringSync();
    expect(personRelationsPrompt, read('person_relations_v2.prompt.md'));
    expect(personRelationsSchema, jsonDecode(read('person_relations_v2.schema.json')));
    expect(relationReconcilePrompt, read('relation_reconcile_v1.prompt.md'));
    expect(relationReconcileSchema, jsonDecode(read('relation_reconcile_v1.schema.json')));
    expect(personPortraitPrompt, read('person_portrait_v1.prompt.md'));
    expect(personPortraitSchema, jsonDecode(read('person_portrait_v1.schema.json')));
  });

  test('人物档案：确认过的人按确认先后编号，带用户自己的资料、和你的关系（有向的分清谁是谁）、标的与核对过的关系、"不是人"的写法', () async {
    await s.x("UPDATE people SET met_on='2020-09-01', note='住在老家' WHERE id='pc'");
    await s.x("INSERT INTO person_aliases (id,person_id,alias,alias_norm,scope,source,created_utc_ms) VALUES ('a1','pa','张哥','张哥','global','user',1)");
    await s.x("INSERT INTO person_fields (id,person_id,label,value,position,created_utc_ms) VALUES ('f1','pa','关系','大学同学',0,1), "
        "('f2','pa','性别','男',1,1), ('f3','pa','生日','3月5日',2,1), ('f4','pb','备用','',0,1)");
    await s.x("INSERT INTO person_tags (id,person_id,tag,created_utc_ms) VALUES ('t1','pa','靠谱',1)");
    await s.x("INSERT INTO person_notes (id,person_id,text,created_utc_ms) VALUES ('n1','pa','大学室友',1)");
    await s.x("INSERT INTO user_relations (relation_key,a_person_id,b_person_id,kind,directed,period,state,created_utc_ms) VALUES "
        "('u1','pb','me','teacher_student',1,'current','active',1), ('u2','me','pd','superior_subordinate',1,'current','active',2), "
        "('u3','pa','pc','friend',0,'past','active',3), ('u4','pa','pd','friend',0,'current','revoked',4)");
    for (final (pair, a, b, label, confidence) in [('pb|pd', 'pb', 'pd', '球友', 'medium'), ('pa|pb', 'pa', 'pb', '同事', 'low')]) {
      await s.x("INSERT INTO relation_beliefs (pair_key,a_person_id,b_person_id,label,category,basis,status,confidence,supported_json,rejected_json,"
          "summary,source_hash,generated_utc_ms,model,prompt_version) VALUES (?,?,?,?,'friend','stated','current',?,'[]','[]','',  'h',1,'m','v')",
          [pair, a, b, label, confidence]);
    }
    await s.x("INSERT INTO rejection_rules (id,kind,rule_key,rejected_utc_ms) VALUES ('x1','not_a_person','他妈',1)");
    final a = await readArchive(s);
    expect(a.text, '人物档案（用户确认过的人；"和你"等资料是用户自己填的，只作参考）：\n'
        'P1 小张｜也叫：张哥｜和你：大学同学｜性别：男｜生日：3月5日｜你的标签：靠谱｜你的看法：大学室友\n'
        'P2 老王｜和你：老师\n'
        'P3 妈妈｜认识于：2020-09-01｜备注：住在老家\n'
        'P4 小李｜和你：你是 TA 的上级\n'
        'P5 张同学\n'
        '已知的人与人关系：\n'
        '- P1 与 P3：以前的朋友（你标的）\n'
        '- P2 与 P4：球友（核对过的）\n'
        '用户说过"不是人"的写法：他妈');
    expect(a.selfId, 'me');
    expect(a.byKey['P4']!.id, 'pd');
    await s.x("UPDATE people SET merged_into='pa' WHERE id='pa2'");
    await s.x("UPDATE people SET archived_utc_ms=1 WHERE id='pc'");
    expect([for (final x in (await readArchive(s)).people) x.line.split('｜').first], ['P1 小张', 'P2 老王', 'P3 小李']);
  });

  group('关系证据', () {
    test('输入：人物档案 + 认出已知的人的卡（一个人也算）；"我"那一端存成"我"；分类、指代判断写进去；内容不变不重抽', () async {
      await card('今天休息。', {});
      final c1 = await card('和小张一起跑步。', {'pa': p}, minute: 1);
      final c2 = await card('和小张、老王一起吃火锅，老王请客。', {'pa': p, 'pb': p}, minute: 2), d = await date(c2);
      fake.replies.add(evidence([
        ev('c1', 'ME', 'P1', '和小张一起跑步', label: '一起跑步'),
        ev('c2', 'P2', 'P1', '老王请客', label: '请客', directed: true, resolve: '请客的是老王'),
        ev('c2', 'P1', 'P2', '和小张、老王一起吃火锅', kind: 'stated', category: '酒友', label: '饭友'),
      ]));
      expect(await runner.runNext(), JobRunResult.done);
      final msg = fake.calls.single.single['content'] as String;
      expect(msg, startsWith('人物档案（用户确认过的人；"和你"等资料是用户自己填的，只作参考）：\nP1 小张\nP2 老王\nP3 妈妈\nP4 小李\nP5 张同学\n'));
      expect(msg, endsWith('\n\n日期：$d\n卡片：\n[c1] 09:01（认出的人：P1 小张（在场））\n和小张一起跑步。\n'
          '[c2] 09:02（认出的人：P1 小张（在场）、P2 老王（在场））\n和小张、老王一起吃火锅，老王请客。'));
      expect(await rel(), [
        {'card_id': c1, 'a_person_id': 'me', 'b_person_id': 'pa', 'type': 'interaction', 'category': 'none', 'label': '一起跑步', 'resolve': '', 'revoked_utc_ms': null},
        {'card_id': c2, 'a_person_id': 'pb', 'b_person_id': 'pa', 'type': 'interaction', 'category': 'none', 'label': '请客', 'resolve': '请客的是老王', 'revoked_utc_ms': null},
        {'card_id': c2, 'a_person_id': 'pa', 'b_person_id': 'pb', 'type': 'stated_relation', 'category': 'other', 'label': '饭友', 'resolve': '', 'revoked_utc_ms': null},
      ]);
      expect((await s.q('SELECT dirty_utc_ms, model, prompt_version FROM relation_days WHERE logical_date=?', [d])).single,
          {'dirty_utc_ms': null, 'model': 'fake-model', 'prompt_version': 'person_relations_v2'});
      expect(await runner.runNext(), isNull);
      await markRelationDayDirty(s, d);
      expect(await runner.runNext(), isNull); // 指纹没变：不重抽
      expect(fake.calls, hasLength(1));
    });

    test('还没有"我"时，有一端是"我"的证据发布时建一个', () async {
      await s.x("DELETE FROM people WHERE id='me'");
      await card('小张请我吃饭。', {'pa': p});
      fake.replies.add(evidence([ev('c1', 'P1', 'ME', '小张请我吃饭', label: '请客', directed: true)]));
      expect(await runner.runNext(), JobRunResult.done);
      final self = (await s.q('SELECT id, display_name FROM people WHERE is_self=1')).single;
      expect(self['display_name'], '我');
      expect((await rel()).single['b_person_id'], self['id']);
    });

    test('那一天还有没认完人的卡：先等；认完再排', () async {
      final c = await card('小张和老王吵架了。', {'pa': p, 'pb': m});
      final w = await cards.writeCard('晚上见了小李。'); // 还要认人
      expect(await runner.runNext(), isNull);
      expect(fake.calls, isEmpty);
      await markObserved(s, w);
      fake.replies.add(evidence([ev('c1', 'P1', 'P2', '小张和老王吵架', label: '吵架', polarity: 'negative')]));
      expect(await runner.runNext(), JobRunResult.done);
      expect((await rel()).single['card_id'], c);
    });

    test('重抽：内容相同的证据留原 id，其余整批替换；用户划掉的那条不再写回', () async {
      final c = await card('小张和老王一起打球。', {'pa': p, 'pb': p});
      fake.replies.add(evidence([ev('c1', 'P1', 'P2', '一起打球', label: '打球'), ev('c1', 'P1', 'P2', '小张和老王', kind: 'referral', label: '提到')]));
      await runner.runNext();
      final before = await evIds();
      await s.x("UPDATE ai_relations SET revoked_utc_ms=1 WHERE label='提到'");
      await cards.editCard(c, '小张和老王一起打球，老王说小张球技好。', expectedRevision: 1);
      await markObserved(s, c, revision: 2);
      await s.x('UPDATE card_people SET card_revision=2 WHERE card_id=?', [c]);
      fake.replies.add(evidence([
        ev('c1', 'P1', 'P2', '一起打球', label: '打球'),
        ev('c1', 'P1', 'P2', '小张和老王', kind: 'referral', label: '提到'),
        ev('c1', 'P2', 'P1', '老王说小张球技好', kind: 'stated', category: 'friend', label: '球友', directed: true),
      ]));
      expect(await runner.runNext(), JobRunResult.done);
      expect([for (final r in await rel()) '${r['label']}:${r['revoked_utc_ms'] != null}'], ['打球:false', '提到:true', '球友:false']);
      expect((await evIds())['打球'], before['打球']);
    });

    test('那一天不再有认出已知的人的卡：删掉 AI 的证据，记成空', () async {
      final c = await card('小张一个人打球。', {'pa': p}), d = await date(c);
      fake.replies.add(evidence([ev('c1', 'ME', 'P1', '小张一个人打球', label: '提到')]));
      await runner.runNext();
      await cards.deleteCard(c);
      expect(await runner.runNext(), isNull);
      expect(await rel(), isEmpty);
      expect((await s.q('SELECT done_hash FROM relation_days WHERE logical_date=?', [d])).single['done_hash'], emptyRelationsHash);
    });

    test('结构不对返修一次；仍不对按失败退避', () async {
      await card('小张和老王一起打球。', {'pa': p, 'pb': p});
      fake.replies.addAll([(error: null, raw: {'edges': []}), (error: null, raw: [])]);
      expect(await runner.runNext(), JobRunResult.retry);
      expect(fake.calls, hasLength(2));
      expect(fake.calls.last.last['content'], contains('顶层应是 {"evidence"'));
    });

    test('全面核对：漏标的日期补上（只有一个人的卡也算）', () async {
      final c = await card('小张一个人打球。', {'pa': p}), d = await date(c);
      await s.x('DELETE FROM relation_days');
      expect(await catchUpRelationDays(s), 1);
      expect((await s.q('SELECT dirty_utc_ms FROM relation_days WHERE logical_date=?', [d])).single['dirty_utc_ms'], isNotNull);
    });

    test('校验：编号写成"P1 小张"也认；card 漏了或写错时用原文唯一对上；两端不是档案里的人或 ME、一端在卡里没有着落、两端相同、原文对不上、类型不对、关系词过长的丢掉；同卡同一对同类只留一条', () async {
      final c1 = await card('小张和老王一起打球，妈妈打电话来。', {'pa': p, 'pb': p});
      final c2 = await card('晚上和小李吃饭。', {'pd': p}, minute: 5);
      final input = (await readRelationsInput(s, await date(c1)))!;
      final archive = await readArchive(s, include: input.people);
      final r = checkRelations({
        'evidence': [
          ev('c1', 'P1', 'P2', '一起 打球', label: '打球', category: 'friend'),
          ev('c1', 'P2', 'P1', '一起打球', label: '球友'),
          {...ev('', 'ME', 'P4', '和小李吃饭', label: '吃饭')}..remove('card'),
          ev('c9', 'P3', 'ME', '妈妈打电话来', label: '打电话'),
          ev('c9', 'P1', 'P2', '吃饭打球'),
          ev('c1', 'P1', 'P9', '一起打球'),
          ev('c1', 'ME', 'ME', '一起打球'),
          ev('c1', 'P1', 'P2', '去爬山', kind: 'stated', category: 'friend'),
          ev('c1', 'P1', 'P2', '一起打球', kind: 'referral', label: '这是一个特别特别长的关系词啊'),
          ev('c1', 'P1', 'P2', '一起打球', kind: 'friend'),
          'x',
          ev('c1', 'P1', 'P2', '一起打球', kind: 'stated', category: 'friend', label: '朋友'),
          ev('c1', 'P1 小张', 'P2（老王）', '小张和老王', kind: 'referral', label: '提到'),
          ev('c1', 'P4', 'P1', '一起打球', kind: 'stated', category: 'friend', label: '球友'),
          ev('c1', 'P1', 'P5', '小张和老王', kind: 'stated', category: 'classmate', label: '同学', resolve: '"小张"就是张同学'),
        ],
      }, input, archive);
      expect(r.structural, isEmpty);
      expect([for (final l in r.links) '${l.label}|${l.cardId == c1 ? 'c1' : l.cardId == c2 ? 'c2' : '?'}|${l.a}-${l.b}|${l.type}|${l.category}'], [
        '打球|c1|pa-pb|interaction|none',
        '吃饭|c2|ME-pd|interaction|none',
        '打电话|c1|pc-ME|interaction|none',
        '朋友|c1|pa-pb|stated_relation|friend',
        '提到|c1|pa-pb|referral|none',
        '同学|c1|pa-pa2|stated_relation|classmate',
      ]);
      expect(r.dropped, hasLength(8), reason: '小李（P4）在这张卡里没有着落：丢掉；张同学（P5）在指代判断里点了名：留下');
      expect(checkRelations({'edges': []}, input, archive).structural, isNotEmpty);
    });
  });

  group('按对核对', () {
    Future<void> extract({bool userPair = true}) async {
      await s.x("INSERT INTO person_fields (id,person_id,label,value,position,created_utc_ms) VALUES ('f1','pa','关系','大学同学',0,1), ('f2','pa','性别','男',1,1)");
      if (userPair) {
        await s.x("INSERT INTO user_relations (relation_key,a_person_id,b_person_id,kind,directed,period,state,created_utc_ms) "
            "VALUES ('u1','pa','pb','colleague',0,'current','active',1)");
      }
      await card('和小张一起跑步。', {'pa': p}, minute: 1);
      await card('他请小张吃火锅。', {'pa': p}, minute: 2);
      fake.replies.add(evidence([
        ev('c1', 'ME', 'P1', '和小张一起跑步', label: '一起跑步'),
        ev('c2', 'P2', 'P1', '他请小张吃火锅', label: '请客', directed: true, resolve: '"他"指老王：上一句在说老王'),
      ]));
      expect(await runner.runNext(), JobRunResult.done);
    }

    test('证据发布后按对排核对：输入有两人的档案、用户自己的说法、全部证据；结论写进去；指纹不变不重做，用户资料变了重做', () async {
      await extract();
      final ids = await evIds();
      final mine = verdict('大学同学', category: 'classmate', basis: 'user', confidence: 'high');
      final theirs = verdict('同事', category: 'colleague', confidence: 'high', supported: ['e1', 'e9'], conflict: '资料说是同事，卡片里更像朋友', summary: '同事，老王请小张吃过饭');
      recFake.replies.addAll([mine, mine, mine, theirs, theirs, theirs]); // 每对独立核对 3 次
      await drain(rec);
      expect({for (final c in recFake.calls) c.single['content']}.toList(), [
        '两个人：\n- ME：用户本人\n- 小张｜和你：大学同学｜性别：男\n用户自己说的和这个人的关系：大学同学\n证据：\n'
            '[e1] 2026-11-28 interaction none「一起跑步」ME—小张 原文：「和小张一起跑步」 指代：无',
        '两个人：\n- 小张｜和你：大学同学｜性别：男\n- 老王\n用户自己标的这两人的关系：小张 与 老王：同事\n证据：\n'
            '[e1] 2026-11-28 interaction none「请客」老王→小张 原文：「他请小张吃火锅」 指代："他"指老王：上一句在说老王',
      ]);
      final b = await beliefs();
      expect(b.keys, unorderedEquals(['me|pa', 'pa|pb']));
      expect([b['me|pa']!['label'], b['me|pa']!['confidence'], b['me|pa']!['supported_json'], b['me|pa']!['model']],
          ['大学同学', 'high', jsonEncode([ids['一起跑步']]), 'rec-model']);
      // 证据只有一条（e9 对不上丢掉）：把握最多 medium
      expect([b['pa|pb']!['category'], b['pa|pb']!['confidence'], b['pa|pb']!['supported_json'], b['pa|pb']!['user_conflict']],
          ['colleague', 'medium', jsonEncode([ids['请客']]), '资料说是同事，卡片里更像朋友']);
      expect(jsonDecode(b['pa|pb']!['votes_json'] as String), [for (var i = 0; i < 3; i++) {'category': 'colleague', 'label': '同事'}]);
      expect(await rec.runNext(), isNull); // 指纹没变
      expect(recFake.calls, hasLength(6));
      await s.x("UPDATE person_fields SET value='高中同学' WHERE id='f1'");
      recFake.always = verdict('同学');
      await drain(rec);
      expect(recFake.calls, hasLength(12)); // 两对都带着小张的资料
    });

    test('没有成立的证据、又不是依据用户资料：分类记 none（不进图谱）；否掉的证据记原因', () async {
      await extract();
      final ids = await evIds();
      recFake.always = verdict('不确定', basis: 'inferred', supported: const [], rejected: [{'id': 'e1', 'reason': '"他"指的不是老王'}, {'id': 'e7', 'reason': 'x'}]);
      await drain(rec);
      final b = (await beliefs())['pa|pb']!;
      expect([b['category'], jsonDecode(b['rejected_json'] as String)], ['none', [{'id': ids['请客'], 'reason': '"他"指的不是老王'}]]);
      expect((await readNetwork(s, today: '2026-11-28')).edges, isEmpty);
    });

    test('证据都没了：结论删掉；还有证据在抽时先不排', () async {
      await extract();
      recFake.always = verdict('朋友');
      await drain(rec);
      await s.x("UPDATE ai_relations SET revoked_utc_ms=1 WHERE label='请客'");
      await s.x("INSERT INTO processing_jobs (id,kind,subject_id,idempotency_key,state,stage,created_utc_ms) "
          "VALUES ('j1','day_relations','2026-11-29','day_relations:2026-11-29','queued','x',1)");
      expect(await enqueueRelationReconcile(s), 0);
      expect((await beliefs()).keys, contains('pa|pb')); // 还在抽证据，先不动
      await s.x("DELETE FROM processing_jobs WHERE id='j1'");
      await enqueueRelationReconcile(s);
      expect((await beliefs()).keys, ['me|pa']);
    });

    test('输出校验：证据编号写成"e1（说明）"也认，对不上的丢掉；否掉的不算支持；证据不到两条把握最多 medium', () {
      final input = ReconcileInput('pa|pb', '输入', {'e1': 'x1', 'e2': 'x2', 'e3': 'x3'});
      final r = checkReconcile({
        'relation': {'label': '球友', 'category': 'friend', 'basis': 'stated', 'status': 'current', 'confidence': 'high'},
        'supported': ['e1（一起打球）', 'e9', 'e3'],
        'rejected': [{'id': 'e2 指代错', 'reason': '说的是别人'}, {'id': 'e3', 'reason': '不成立'}],
        'user_conflict': '', 'summary': '一起打球',
      }, input).result!;
      expect([r.supported, r.rejected, r.confidence], [['x1'], [{'id': 'x2', 'reason': '说的是别人'}, {'id': 'x3', 'reason': '不成立'}], 'medium']);
    });

    test('格式不对的那次作废、多发一次补足；合格的不到两份按失败退避', () async {
      await card('和小张一起跑步。', {'pa': p});
      fake.replies.add(evidence([ev('c1', 'ME', 'P1', '和小张一起跑步', label: '一起跑步')]));
      await runner.runNext();
      final bad = (error: null, raw: {'relation': {'label': ''}});
      recFake.replies.addAll([bad, verdict('朋友'), verdict('朋友'), verdict('朋友')]);
      expect(await rec.runNext(), JobRunResult.done);
      expect(recFake.calls, hasLength(4));
      recFake.calls.clear();
      await s.x("DELETE FROM relation_beliefs");
      recFake.always = bad;
      await markRelationDayDirty(s, '2026-11-28');
      expect(await rec.runNext(), JobRunResult.retry);
      expect(recFake.calls, hasLength(4));
    });

    test('几次核对不一致：不画边、不进档案，交给用户——"是"记成用户标的关系（问题消失，可撤销），"不是"划掉证据和结论', () async {
      await extract(userPair: false);
      recFake.replies.addAll([verdict('一起跑步', category: 'friend', basis: 'user'), verdict('一起跑步', category: 'friend', basis: 'user'),
        verdict('一起跑步', category: 'friend', basis: 'user'), verdict('同门', category: 'lab'), verdict('认识', category: 'acquaintance'), verdict('同门', category: 'lab')]);
      await drain(rec);
      var net = await readNetwork(s, today: '2026-11-28');
      expect([net.edges, [for (final q in net.questions) '${q.id}:${q.proposal}']], [isEmpty, ['pa|pb:(category: lab, label: 同门)']]);
      expect((await readArchive(s)).text, contains('已知的人与人关系：无'));
      final undo = await peopleCommands(s).confirmRelation('pb', 'pa');
      expect(await s.q("SELECT a_person_id, b_person_id, kind, directed, period, label FROM user_relations WHERE state='active'"),
          [{'a_person_id': 'pa', 'b_person_id': 'pb', 'kind': 'lab', 'directed': 0, 'period': 'current', 'label': '同门'}]);
      net = await readNetwork(s, today: '2026-11-28');
      expect(net.questions, isEmpty);
      expect((await readArchive(s)).text, contains('- P1 与 P2：同门（你标的）'));
      await UndoCommands(s).undo(undo);
      expect((await readNetwork(s, today: '2026-11-28')).questions, hasLength(1));
      await revokeBelief(s, 'pa', 'pb');
      expect([(await readNetwork(s, today: '2026-11-28')).questions, (await beliefs()).keys], [isEmpty, ['me|pa']]);
    });
  });

  group('关系网', () {
    Future<void> belief(String pair, String label, {String category = 'friend', String confidence = 'medium', List<String> supported = const [],
        String conflict = ''}) {
      final [a, b] = pair.split('|');
      return s.x("INSERT INTO relation_beliefs (pair_key,a_person_id,b_person_id,label,category,basis,status,confidence,supported_json,rejected_json,"
          "user_conflict,summary,source_hash,generated_utc_ms,model,prompt_version) VALUES (?,?,?,?,?,'stated','current',?,?,'[]',?,'',  'h',1,'m','v')",
          [pair, a, b, label, category, confidence, jsonEncode(supported), conflict]);
    }

    test('边只用核对后的结论（分类 none、把握 low 的不算）；和"我"的单独放；合并的人归到一起；只是一起被提到不算相连', () async {
      final c1 = await card('和小张、老王吃饭。', {'pa': p, 'pb': p, 'me': p}, at: DateTime.utc(2026, 11, 20, 4).millisecondsSinceEpoch);
      await card('妈妈说小张很懂事。', {'pc': m, 'pa2': m});
      final c3 = await card('老王介绍小李给我认识。', {'pb': p, 'pd': m});
      await s.x("UPDATE people SET merged_into='pa' WHERE id='pa2'");
      await s.x("INSERT INTO ai_relations (id,logical_date,card_id,a_person_id,b_person_id,type,label,polarity,directed,quote,created_utc_ms) VALUES "
          "('e1','2026-11-28',?,'pb','pd','referral','介绍','positive',1,'老王介绍小李',1), ('e2','2026-11-20',?,'me','pa','interaction','吃饭','positive',0,'和小张',1)",
          [c3, c1]);
      await belief('pb|pd', '老王介绍的', category: 'acquaintance', supported: ['e1', 'gone']);
      await belief('pa2|pb', '同事', category: 'colleague'); // 张同学合并进了小张
      await belief('pa|pc', '没关系', category: 'none');
      await belief('pc|pd', '邻居', confidence: 'low');
      await belief('me|pa', '朋友', supported: ['e2'], conflict: '资料说没见过面');
      final net = await readNetwork(s, today: '2026-11-28');
      expect(net.names.keys, unorderedEquals(['pa', 'pb', 'pc', 'pd']));
      expect([for (final e in net.edges) '${e.a}-${e.b}:${e.label}'], ['pa-pb:同事', 'pb-pd:老王介绍的']);
      expect([net.edgesOf('pd').single.cards, net.edgesOf('pd').single.evidence], [[c3], ['e1']]);
      expect([net.toMe.keys, net.toMe['pa']!.userConflict, net.toMe['pa']!.cards], [['pa'], '资料说没见过面', [c1]]);
      expect(net.between('pd', 'pb')!.label, '老王介绍的');
      expect(net.metrics('pa')!.neighbors, {'pb'}); // 和妈妈只是一起被提到，"没关系"也不算
      expect(net.metrics('pb')!.neighbors, {'pa', 'pd'});
      expect(net.metrics('pb')!.bridges, 1); // 小张和小李不相连
      expect(net.metrics('pc')!.neighbors, isEmpty); // 把握 low 的不算
      expect(net.metrics('pa')!.cards, 2); // 合并进来的"张同学"那张也算
      expect(net.cooccur[pairOf('pa', 'pc')], hasLength(1));
      expect(net.metrics('pa')!.first, '2026-11-20');
      expect(net.metrics('pc')!.tie, closeTo(0.5, 1e-9));
    });

    test('"不对"：两人之间的证据全部划掉、结论删掉；撤销后原样恢复', () async {
      final c = await card('老王介绍小李给我认识。', {'pb': p, 'pd': m});
      await s.x("INSERT INTO ai_relations (id,logical_date,card_id,a_person_id,b_person_id,type,label,polarity,directed,quote,created_utc_ms) VALUES "
          "('e1','2026-11-28',?,'pb','pd','referral','介绍','positive',1,'老王介绍小李',1), ('e2','2026-11-28',?,'pd','pb','interaction','认识','positive',0,'认识',1), "
          "('e3','2026-11-28',?,'pb','pa','interaction','别的','positive',0,'老王',1)", [c, c, c]);
      await belief('pb|pd', '老王介绍的', supported: ['e1', 'e2']);
      final before = await beliefs();
      final undo = await revokeBelief(s, 'pd', 'pb');
      expect([for (final r in await s.q('SELECT id FROM ai_relations WHERE revoked_utc_ms IS NOT NULL ORDER BY id')) r['id']], ['e1', 'e2']);
      expect(await beliefs(), isEmpty);
      await undoBeliefRevocation(s, undo);
      expect(await s.q('SELECT id FROM ai_relations WHERE revoked_utc_ms IS NOT NULL'), isEmpty);
      expect(await beliefs(), before);
    });
  });
}
