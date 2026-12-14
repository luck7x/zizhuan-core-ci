// 人与人之间的关系网（2026-12-14）：按天抽关系要等那一天认完人；发布整批替换那一天的边、用户划掉的不写回；内容不变不重抽；
// 那一天没有两人以上的卡就清掉；校验丢掉编号不对、人不在卡里、原文对不上的边。网络指标：只是一起被提到不算相连，合并的人归到一起，"我"不进网。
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
import 'package:zizhuan_core/people/src/network/person_network.dart';
import 'package:zizhuan_core/people/src/network/relations_check.dart';
import 'package:zizhuan_core/people/src/network/relations_input.dart';
import 'package:zizhuan_core/people/src/network/relations_jobs.dart';
import 'package:zizhuan_core/people/src/network/relations_runner.dart';

import '../support/fake_task_model.dart';
import '../support/people_source.dart' show markObserved;

Map<String, Object?> edge(String card, String a, String b, String quote,
        {String type = 'interaction', String label = '一起吃饭', String polarity = 'positive', bool directed = false}) =>
    {'card': card, 'a': a, 'b': b, 'type': type, 'label': label, 'polarity': polarity, 'directed': directed, 'quote': quote};

ModelReply edges(List<Map<String, Object?>> l) => (error: null, raw: {'edges': l});

void main() {
  setUpAll(tzdata.initializeTimeZones);
  late AppDb db;
  late Store s;
  late CardCommands cards;
  late FakeTaskModel fake;
  late DayRelationsRunner runner;
  var n = 0;

  setUp(() async {
    db = assembledDb(NativeDatabase.memory());
    s = assembledStore(db, FakeClock(DateTime.utc(2026, 11, 28, 1).millisecondsSinceEpoch), newId: sequentialIds('r')); // 上海 09:00
    cards = cardCommands(s);
    fake = FakeTaskModel();
    runner = DayRelationsRunner(s, fake);
    await s.x("INSERT INTO people (id, display_name, palette_id, is_self, confirmed_utc_ms) VALUES ('me','我',0,1,1), ('pa','小张',1,0,1), "
        "('pb','老王',2,0,1), ('pc','妈妈',3,0,1), ('pd','小李',4,0,1), ('pa2','张同学',5,0,1)");
    n = 0;
  });
  tearDown(() => db.close());

  /// 写一张已经认过人的卡：[people] 人物 id → 在场 / 提到。
  Future<String> card(String text, Map<String, String> people, {int? at}) async {
    final c = await cards.writeCard(text, autoAnalyze: false, inputUtcMs: at);
    await markObserved(s, c);
    for (final MapEntry(:key, :value) in people.entries) {
      await s.x("INSERT INTO card_people (id,card_id,card_revision,observation_id,segment,person_id,role,surface,source) VALUES (?,?,1,'obs',0,?,?,?,'ai')",
          ['m${++n}', c, key, value, key]);
    }
    return c;
  }

  Future<String> date(String c) async => (await s.q('SELECT record_date FROM cards WHERE id=?', [c])).single['record_date'] as String;
  Future<List<Row>> rel() => s.q('SELECT card_id, a_person_id, b_person_id, type, label, revoked_utc_ms FROM ai_relations ORDER BY rowid');
  const p = 'participant', m = 'mentioned';

  test('随包的提示词与 schema 和 lab/model-contract 逐字一致（改了来源要重新运行 tools/gen_person_network_assets.py）', () {
    String read(String f) => File('../../../lab/model-contract/$f').readAsStringSync();
    expect(personRelationsPrompt, read('person_relations_v1.prompt.md'));
    expect(personRelationsSchema, jsonDecode(read('person_relations_v1.schema.json')));
    expect(personPortraitPrompt, read('person_portrait_v1.prompt.md'));
    expect(personPortraitSchema, jsonDecode(read('person_portrait_v1.schema.json')));
  });

  group('抽取', () {
    test('输入只放两人以上的卡，人物用 P 编号；发布写边、记成功指纹；内容不变不重抽', () async {
      await card('一个人跑步。', {'pa': p});
      final c = await card('和小张、老王一起吃火锅，老王请客。', {'pa': p, 'pb': p}), d = await date(c);
      fake.replies.add(edges([edge('c1', 'P1', 'P2', '老王请客', label: '请客', directed: true)]));
      expect(await runner.runNext(), JobRunResult.done);
      final msg = fake.calls.single.single['content'] as String;
      expect(msg, contains('P1 小张\nP2 老王'));
      expect(msg, contains('[c1] 09:00（P1 小张（在场）、P2 老王（在场））\n和小张、老王一起吃火锅'));
      expect(msg, isNot(contains('一个人跑步')));
      expect(await rel(), [{'card_id': c, 'a_person_id': 'pa', 'b_person_id': 'pb', 'type': 'interaction', 'label': '请客', 'revoked_utc_ms': null}]);
      expect((await s.q('SELECT dirty_utc_ms, model FROM relation_days WHERE logical_date=?', [d])).single, {'dirty_utc_ms': null, 'model': 'fake-model'});
      expect(await runner.runNext(), isNull);
      await markRelationDayDirty(s, d);
      expect(await runner.runNext(), isNull); // 指纹没变：不重抽
      expect(fake.calls, hasLength(1));
    });

    test('那一天还有没认完人的卡：先等；认完再排', () async {
      final c = await card('小张和老王吵架了。', {'pa': p, 'pb': m});
      final w = await cards.writeCard('晚上见了小李。'); // 还要认人
      expect(await runner.runNext(), isNull);
      expect(fake.calls, isEmpty);
      await markObserved(s, w);
      fake.replies.add(edges([edge('c1', 'P1', 'P2', '小张和老王吵架', label: '吵架', polarity: 'negative')]));
      expect(await runner.runNext(), JobRunResult.done);
      expect((await rel()).single['card_id'], c);
    });

    test('重抽整批替换那一天的边；用户划掉的那条不再写回', () async {
      final c = await card('小张和老王一起打球。', {'pa': p, 'pb': p}), d = await date(c);
      fake.replies.add(edges([edge('c1', 'P1', 'P2', '一起打球', label: '打球')]));
      await runner.runNext();
      await s.x('UPDATE ai_relations SET revoked_utc_ms=1');
      await cards.editCard(c, '小张和老王一起打球，老王说小张球技好。', expectedRevision: 1);
      await markObserved(s, c, revision: 2);
      await s.x("UPDATE card_people SET card_revision=2 WHERE card_id=?", [c]);
      fake.replies.add(edges([
        edge('c1', 'P1', 'P2', '一起打球', label: '打球'),
        edge('c1', 'P2', 'P1', '老王说小张球技好', type: 'referral', label: '称赞', directed: true),
      ]));
      expect(await runner.runNext(), JobRunResult.done);
      expect([for (final r in await rel()) '${r['label']}:${r['revoked_utc_ms'] != null}'], ['打球:true', '称赞:false']);
      expect((await s.q('SELECT done_hash FROM relation_days WHERE logical_date=?', [d])).single['done_hash'], isNot(emptyRelationsHash));
    });

    test('那一天不再有两人以上的卡：删掉 AI 的边，记成空', () async {
      final c = await card('小张和老王一起打球。', {'pa': p, 'pb': p}), d = await date(c);
      fake.replies.add(edges([edge('c1', 'P1', 'P2', '一起打球', label: '打球')]));
      await runner.runNext();
      await cards.deleteCard(c);
      expect(await runner.runNext(), isNull);
      expect(await rel(), isEmpty);
      expect((await s.q('SELECT done_hash FROM relation_days WHERE logical_date=?', [d])).single['done_hash'], emptyRelationsHash);
    });

    test('结构不对返修一次；仍不对按失败退避', () async {
      await card('小张和老王一起打球。', {'pa': p, 'pb': p});
      fake.replies.addAll([(error: null, raw: {'links': []}), (error: null, raw: [])]);
      expect(await runner.runNext(), JobRunResult.retry);
      expect(fake.calls, hasLength(2));
      expect(fake.calls.last.last['content'], contains('顶层应是'));
    });

    test('全面核对：漏标的日期补上', () async {
      final c = await card('小张和老王一起打球。', {'pa': p, 'pb': p}), d = await date(c);
      await s.x('DELETE FROM relation_days');
      expect(await catchUpRelationDays(s), 1);
      expect((await s.q('SELECT dirty_utc_ms FROM relation_days WHERE logical_date=?', [d])).single['dirty_utc_ms'], isNotNull);
    });
  });

  test('校验：编号不存在、人不在这张卡、原文对不上、关系词过长的丢掉；同卡同一对同类只留一条', () async {
    await card('小张和老王一起打球，妈妈打电话来。', {'pa': p, 'pb': p});
    final input = (await readRelationsInput(s, await date((await s.q('SELECT id FROM cards')).single['id'] as String)))!;
    final r = checkRelations({
      'edges': [
        edge('c1', 'P1', 'P2', '一起 打球', label: '打球'),
        edge('c1', 'P2', 'P1', '一起打球', label: '球友'),
        edge('c9', 'P1', 'P2', '一起打球'),
        edge('c1', 'P1', 'P3', '一起打球'),
        edge('c1', 'P1', 'P2', '去爬山', type: 'stated_relation'),
        edge('c1', 'P1', 'P2', '一起打球', type: 'referral', label: '这是一个特别特别长的关系词啊'),
      ],
    }, input);
    expect(r.structural, isEmpty);
    expect([for (final l in r.links) l.label], ['打球']);
    expect(r.dropped, hasLength(4));
  });

  group('网络指标', () {
    test('只是一起被提到不算相连；两人都在场或有 AI 边才算；合并的人归到一起；"我"不进网', () async {
      await card('和小张、老王吃饭。', {'pa': p, 'pb': p, 'me': p}, at: DateTime.utc(2026, 11, 20, 4).millisecondsSinceEpoch);
      await card('妈妈说小张很懂事。', {'pc': m, 'pa2': m});
      await card('老王介绍小李给我认识。', {'pb': p, 'pd': m});
      await s.x("UPDATE people SET merged_into='pa' WHERE id='pa2'");
      final c3 = (await s.q("SELECT id FROM cards WHERE content LIKE '老王介绍%'")).single['id'] as String;
      await s.x("INSERT INTO ai_relations (id,logical_date,card_id,a_person_id,b_person_id,type,label,polarity,directed,quote,created_utc_ms) "
          "VALUES ('e1','2026-11-28',?,'pb','pd','referral','介绍','positive',1,'老王介绍小李',1)", [c3]);
      final net = await readNetwork(s, today: '2026-11-28');
      expect(net.names.keys, unorderedEquals(['pa', 'pb', 'pc', 'pd']));
      expect(net.metrics('pa')!.neighbors, {'pb'}); // 和妈妈只是一起被提到
      expect(net.metrics('pb')!.neighbors, {'pa', 'pd'});
      expect(net.metrics('pb')!.bridges, 1); // 小张和小李不相连
      expect(net.metrics('pb')!.clustering, 0);
      expect(net.metrics('pa')!.cards, 2); // 合并进来的"张同学"那张也算
      expect(net.cooccur[pairOf('pa', 'pc')], hasLength(1));
      expect(net.metrics('pa')!.first, '2026-11-20');
      expect(net.metrics('pc')!.tie, closeTo(0.5, 1e-9));
      expect(net.edgesOf('pd').single.label, '介绍');
    });
  });
}
