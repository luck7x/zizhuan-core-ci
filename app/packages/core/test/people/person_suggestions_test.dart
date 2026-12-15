import 'dart:convert';
import 'dart:io';

import 'package:drift/native.dart';
import 'package:test/test.dart';
import 'package:timezone/data/latest.dart' as tzdata;
import 'package:zizhuan_core/infra/src/ai/clients.dart';
import 'package:zizhuan_core/infra/src/ai/envelope.dart';
import 'package:zizhuan_core/people/src/ai/person_info_planner.dart';
import 'package:zizhuan_core/people/src/ai/person_info_v1_assets.dart';
import 'package:zizhuan_core/people/src/ai/group_name_planner.dart';
import 'package:zizhuan_core/people/src/commands/people.dart';
import 'package:zizhuan_core/undo/src/undo.dart';
import 'package:zizhuan_core/base/src/clock.dart';
import 'package:zizhuan_core/base/src/ids.dart';
import 'package:zizhuan_core/infra/src/db/database.dart';
import 'package:zizhuan_core/people/src/domain/group_candidates.dart';
import 'package:zizhuan_core/people/src/pipeline/group_suggestions.dart';
import 'package:zizhuan_core/people/src/pipeline/person_info_context.dart';
import 'package:zizhuan_core/people/src/pipeline/person_info_runner.dart';
import 'package:zizhuan_core/infra/src/db/store.dart';

import '../support/people_source.dart';
import 'day_people_runner_test.dart' show FakePeople;
import 'package:zizhuan_core/infra/src/jobs/job_queue.dart';
import 'package:zizhuan_core/assembly/assembly.dart';
import 'package:zizhuan_core/people/src/people_card_collaborator.dart' show recognizeCardPeople;

class InfoHttp extends ModelHttp {
  int calls = 0;
  int status = 200;
  List<Map> suggestions = [];
  @override
  Future<HttpOutcome> postJson(
    Uri uri,
    String bearer,
    Object body, {
    Duration total = const Duration(seconds: 30),
    Map<String, String> headers = const {},
  }) async {
    calls++;
    if (status != 200) {
      return HttpOutcome(status, {'error': 'test'}, Duration.zero);
    }
    expect(((body as Map)['response_format'] as Map)['type'], 'json_schema');
    expect(
      ((body['response_format'] as Map)['json_schema'] as Map)['name'],
      personInfoV1PromptVersion,
    );
    return HttpOutcome(200, {
      'choices': [
        {
          'message': {
            'content': jsonEncode({'suggestions': suggestions}),
          },
          'finish_reason': 'stop',
        },
      ],
    }, Duration.zero);
  }
}

class FailingGroupName implements GroupNamePlanner {
  @override
  Future<String?> name(List<String> summaries, List<String> titles) async =>
      throw StateError('offline');
}

class NameHttp extends ModelHttp {
  int calls = 0;
  @override
  Future<HttpOutcome> postJson(
    Uri uri,
    String bearer,
    Object body, {
    Duration total = const Duration(seconds: 30),
    Map<String, String> headers = const {},
  }) async {
    calls++;
    final payload = body as Map,
        state = payload['state'] as Map,
        names = state['names'] as Map;
    expect(names.length, lessThanOrEqualTo(5));
    for (final value in names.values) {
      expect((value as String).runes.length, lessThanOrEqualTo(6));
    }
    final question = ((payload['questions'] as Map)['name'] as Map);
    expect(question['instructions'] as String, contains('`names`'));
    expect(
      question['instructions'] as String,
      isNot(matches(RegExp(r'[\u4e00-\u9fff]'))),
    );
    return HttpOutcome(200, {
      'success': true,
      'errors': [],
      'result': {
        'answers': {
          'name': {
            'choice': 'n0',
            'confidence': .9,
            'probabilities': {
              for (final key in (question['criteria'] as Map).keys)
                key: key == 'n0' ? 1.0 : 0.0,
            },
          },
        },
      },
    }, Duration.zero);
  }
}

void main() {
  setUpAll(tzdata.initializeTimeZones);
  late AppDb db;
  late Store s;
  late FakeClock clock;
  late PeopleCommands people;
  setUp(() async {
    db = assembledDb(NativeDatabase.memory());
    clock = FakeClock(DateTime.utc(2026, 11, 19, 12).millisecondsSinceEpoch);
    s = assembledStore(db, clock, newId: sequentialIds('info'));
    people = peopleCommands(s);
    for (final name in ['乔宁', '许岚', '陆青', '林晓', '周乔']) {
      await s.x(
        'INSERT INTO people(id,display_name,palette_id,confirmed_utc_ms) VALUES (?,?,0,?)',
        [name, name, s.now],
      );
      await s.x(
        "INSERT INTO person_aliases(id,person_id,alias,alias_norm,source,scope,created_utc_ms) VALUES (?,?,?,?,'user','global',?)",
        [s.newId(), name, name, name, s.now],
      );
    }
  });
  tearDown(() => db.close());
  Future<String> publish(String text) async {
    final names = ['乔宁', '许岚', '陆青', '林晓', '周乔'].where(text.contains).toList();
    final card = await cardCommands(s).writeCard(text);
    await publishSource(s, card, extraction(
      text,
      [for (final (i, name) in names.indexed) person('p$i', name)],
      [
        for (final m in RegExp(r'[^。]*。|[^。]+$').allMatches(text))
          [for (final (i, name) in names.indexed) if (m[0]!.contains(name)) mention('p$i')],
      ],
    ));
    return card;
  }

  // 全天整理里一起参与的条目（真实读取见 scene_read_test）
  final moments = <SharedMoment>[];
  String? asked;
  Future<int> suggestGroups({GroupNamePlanner? planner}) => enqueueGroupSuggestions(s, planner: planner, momentsOf: (_, from, to) async {
        asked = '$from..$to';
        return moments;
      });
  Future<void> cooccur({bool five = false}) async {
    final people = {'乔宁', '许岚', '陆青', if (five) ...{'林晓', '周乔'}};
    moments
      ..clear()
      ..addAll([
        (id: 'one', title: '一起讨论论文', cards: {'a'}, people: people),
        (id: 'two', title: '又聚在一起', cards: {'b'}, people: people),
      ]);
  }

  test('新增三条才排person_info，无凭据等待，公共入口唤醒后完成；看过的不重复计数', () async {
    await publish('乔宁在海城大学读研。');
    await publish('乔宁今天忙着写论文。');
    expect(await enqueuePersonInfo(s, personId: '乔宁'), 0);
    final third = await publish('乔宁说喜欢打球。');
    expect(
      (await s.q("SELECT * FROM processing_jobs WHERE kind='person_info'")),
      isEmpty,
    );
    expect(await enqueuePersonInfo(s, personId: '乔宁'), 1);
    expect(await enqueuePersonInfo(s, personId: '乔宁'), 0);
    final http = InfoHttp();
    addTearDown(http.close);
    final missing = PersonInfoPlanner(
      http,
      base: 'https://example.test/v1',
      key: '',
      model: 'test',
    );
    expect(
      await PersonInfoRunner(s, missing).runNext(),
      JobRunResult.waiting,
    );
    expect(http.calls, 0);
    final job = (await s.q(
      "SELECT * FROM processing_jobs WHERE kind='person_info'",
    )).single;
    expect(job['state'], 'waiting_dependency');
    expect(job['last_error_class'], 'credentials');
    http.suggestions = [
      {'label': '爱好', 'value': '打球', 'card_id': third, 'quote': '乔宁说喜欢打球。'},
    ];
    await resumeModelService(s);
    expect((await s.q("SELECT state FROM processing_jobs WHERE kind='person_info'")).single['state'],'queued');
    final runner = PersonInfoRunner(
      s,
      PersonInfoPlanner(
        http,
        base: 'https://example.test/v1',
        key: 'test',
        model: 'test',
      ),
    );
    expect(await runner.runNext(), JobRunResult.done);
    expect(http.calls, 1);
    expect((await readFieldSuggestions(s, '乔宁')).single.value, '打球');
    expect(await runner.runNext(), isNull);
    expect(await enqueuePersonInfo(s, personId: '乔宁'), 0);
    expect((await personInfoSeen(s, '乔宁')), hasLength(3));
  });

  test('person_info永久失败不在kick循环里重新建任务', () async {
    for (var i = 0; i < 3; i++) {
      await publish('乔宁记录第$i次。');
    }
    final http = InfoHttp()..status = 400;
    addTearDown(http.close);
    final runner = PersonInfoRunner(
      s,
      PersonInfoPlanner(
        http,
        base: 'https://example.test/v1',
        key: 'test',
        model: 'test',
      ),
    );
    expect(await runner.runNext(), JobRunResult.dead);
    expect(await runner.runNext(), isNull);
    expect(
      await s.q("SELECT * FROM processing_jobs WHERE kind='person_info'"),
      hasLength(1),
    );
  });

  test('person_info每日额度满时任务次日重试且不请求，次日完成', () async {
    for (var i = 0; i < 3; i++) {
      await publish('乔宁记录第$i次。');
    }
    final http = InfoHttp();
    addTearDown(http.close);
    final runner = PersonInfoRunner(
      s,
      PersonInfoPlanner(
        http,
        base: 'https://example.test/v1',
        key: 'test',
        model: 'test',
      ),
    );
    await s.x(
      "INSERT INTO settings(name,value_json) VALUES ('person_info_requests:2026-11-19','20')",
    );
    expect(await runner.runNext(), JobRunResult.waiting);
    expect(http.calls, 0);
    expect(
      (await s.q(
        "SELECT state,last_error_class FROM processing_jobs WHERE kind='person_info'",
      )).single,
      {'state': 'retry_wait', 'last_error_class': 'quota'},
    );
    clock.advance(const Duration(days: 1));
    expect(await runner.runNext(), JobRunResult.done);
    expect(http.calls, 1);
  });

  test('clef从至多五个六字原文候选中命名，无凭据不请求并退回默认名', () async {
    final http = NameHttp();
    addTearDown(http.close);
    expect(
      groupNameCandidates(
        ['讨论论文。', '一起写作业', '去图书馆', '聚餐', '聊天'],
        ['课题伙伴关系很密切', '课题伙伴关系很密切'],
      ).length,
      5,
    );
    final named = ClefGroupNamePlanner(
      s,
      CloudflareAi(http, account: 'account', token: 'token'),
    );
    expect(await named.name(['讨论论文。'], ['论文伙伴']), '论文伙伴');
    expect(http.calls, 1);
    await cooccur();
    final missing = ClefGroupNamePlanner(
      s,
      CloudflareAi(http, account: '', token: 'token'),
    );
    expect(await suggestGroups(planner: missing), 1);
    expect((await readGroupSuggestions(s)).single.name, '常一起的人');
    expect(http.calls, 1);
  });

  test('假人物规划器的明确事实经quote校验入库，接受写字段且一次撤销回open', () async {
    final card = await publish('乔宁在海城大学读研。'),
        context = (await readPersonInfoContext(s, '乔宁'))!,
        http = InfoHttp();
    addTearDown(http.close);
    http.suggestions = [
      {'label': '学校', 'value': '海城大学', 'card_id': card, 'quote': '乔宁在海城大学读研。'},
    ];
    final planner = PersonInfoPlanner(
      http,
      base: 'https://example.test/v1',
      key: 'test',
      model: 'test',
    );
    final result = await planner.plan(
      context.input,
      beforeRequest: () async {},
    );
    expect(
      await publishPersonInfoSuggestions(s, context, result.suggestions),
      1,
    );
    final suggestion = (await readFieldSuggestions(s, '乔宁')).single;
    expect(suggestion.quote, '乔宁在海城大学读研。');
    final command = await people.acceptFieldSuggestion(suggestion.id);
    expect((await readPersonFields(s, '乔宁')).single.label, '学校');
    expect(await readFieldSuggestions(s, '乔宁'), isEmpty);
    await UndoCommands(s).undo(command);
    expect(await readPersonFields(s, '乔宁'), isEmpty);
    expect((await readFieldSuggestions(s, '乔宁')).single, suggestion);
  });

  test('人物建议不用后同label/value不再出现，撤销重开；已有资料不重复', () async {
    final card = await publish('乔宁在海城大学读研。'),
        context = (await readPersonInfoContext(s, '乔宁'))!;
    final proposed = [
      {'label': '学校', 'value': '海城大学', 'card_id': card, 'quote': '乔宁在海城大学读研。'},
    ];
    await publishPersonInfoSuggestions(s, context, proposed);
    final id = (await readFieldSuggestions(s, '乔宁')).single.id;
    final dismissed = await people.dismissFieldSuggestion(id);
    expect(
      await publishPersonInfoSuggestions(
        s,
        (await readPersonInfoContext(s, '乔宁'))!,
        proposed,
      ),
      0,
    );
    expect(await readFieldSuggestions(s, '乔宁'), isEmpty);
    await UndoCommands(s).undo(dismissed);
    expect((await readFieldSuggestions(s, '乔宁')).single.id, id);
    await people.acceptFieldSuggestion(id);
    expect(
      await publishPersonInfoSuggestions(
        s,
        (await readPersonInfoContext(s, '乔宁'))!,
        proposed,
      ),
      0,
    );
    expect(await s.q('SELECT * FROM person_field_suggestions'), hasLength(1));
  });

  test('人物证据仅取最近30条，拒绝伪造引用/长label，最多五条，正式资产一致', () async {
    String? latest;
    for (var i = 0; i < 31; i++) {
      latest = await publish('乔宁记录第$i次见面。');
      clock.advance(const Duration(minutes: 1));
    }
    final ctx = (await readPersonInfoContext(s, '乔宁'))!;
    expect(ctx.allEventKeys, hasLength(31));
    expect(ctx.input['evidence'] as List, hasLength(30));
    final text = ((ctx.input['evidence'] as List).first as Map)['text'];
    final proposals = [
      {'label': '这标签实在太长了', 'value': '', 'card_id': latest, 'quote': text},
      {'label': '城市', 'value': '海城', 'card_id': latest, 'quote': '原文没有的句子'},
      for (var i = 0; i < 6; i++)
        {'label': '标签$i', 'value': '', 'card_id': latest, 'quote': text},
    ];
    expect(validatedPersonInfoSuggestions(ctx, proposals), hasLength(5));
    expect(
      personInfoV1Prompt,
      File('../../../lab/model-contract/person_info_v1.prompt.md')
          .readAsStringSync(),
    );
    expect(
      personInfoV1Schema,
      jsonDecode(
        File('../../../lab/model-contract/person_info_v1.schema.json')
            .readAsStringSync(),
      ),
    );
  });

  test('整卡一段的卡：证据只给提到这个人的小句；引文必须在原文里连续', () async {
    const text = '乔宁在海城大学读研，我在家写代码，晚上乔宁请我吃面';
    final card = await publish(text), context = (await readPersonInfoContext(s, '乔宁'))!;
    final evidence = ((context.input['evidence'] as List).single as Map)['text'] as String;
    expect(evidence, contains('乔宁在海城大学读研'));
    expect(evidence, contains('乔宁请我吃面'));
    expect(evidence, isNot(contains('写代码')));
    // 两个小句拼起来的引文：模型看到的文字里有，原文里没有
    final joined = evidence.substring(evidence.indexOf('读研'), evidence.indexOf('请我'));
    expect([evidence.contains(joined), text.contains(joined)], [true, false]);
    expect(await publishPersonInfoSuggestions(s, context, [
      {'label': '学校', 'value': '假的', 'card_id': card, 'quote': joined},
      {'label': '学校', 'value': '海城大学', 'card_id': card, 'quote': '乔宁在海城大学读研'},
    ]), 1);
    expect((await readFieldSuggestions(s, '乔宁')).single.value, '海城大学');
  });

  test('人工补的人没有位置：证据给全文；老卡（分成几段的）只给所在的那一段', () async {
    const whole = '今天开会，下午写论文';
    final card = await publish(whole);
    await personCorrections(s).addMention(card, (await segmentKeys(s, card)).single, '乔宁', 'participant', expected: await versionOf(s, card));
    String textOf(PersonInfoContext c, String id) =>
        (c.input['evidence'] as List).cast<Map>().singleWhere((e) => e['card_id'] == id)['text'] as String;
    expect(textOf((await readPersonInfoContext(s, '乔宁'))!, card), whole);
    final old = await publish('乔宁来了，聊了聊天。后来我回家了。');
    expect(textOf((await readPersonInfoContext(s, '乔宁'))!, old), '乔宁来了，聊了聊天。');
  });

  test('老卡换成整卡一段：看过其中一段就算看过，不当成新增；没看过的照旧算', () async {
    final card = await publish('乔宁来了。后来乔宁走了。'), keys = await segmentKeys(s, card);
    expect(keys, hasLength(2));
    Future<void> seen(String person, List<String> keys) =>
        s.x('INSERT INTO settings(name,value_json) VALUES (?,?)', ['person_info_seen:$person', jsonEncode(keys)]);
    await seen('乔宁', [keys.last, 'other']);
    await seen('许岚', ['other']);
    await recognizeCardPeople(s, card);
    final model = FakePeople()
      ..replies.add((ids) => {'cards': [{'card': ids.single, 'people': [{'name': '乔宁', 'note': '', 'role': 'with', 'kind': 'new'}]}]});
    expect(await dayPeopleRunner(s, model).runNext(), JobRunResult.done);
    expect(await segmentKeys(s, card), ['card:$card']);
    expect(await personInfoSeen(s, '乔宁'), {keys.last, 'other', 'card:$card'});
    expect(await personInfoSeen(s, '许岚'), {'other'});
    expect((await readPersonInfoContext(s, '乔宁'))!.allEventKeys.difference(await personInfoSeen(s, '乔宁')), isEmpty);
    // 已经是整卡一段的，再认一次键不变，也不会重复记
    await recognizeCardPeople(s, card);
    model.replies.add((ids) => {'cards': [{'card': ids.single, 'people': [{'name': '乔宁', 'note': '', 'role': 'with', 'kind': 'new'}]}]});
    expect(await dayPeopleRunner(s, model).runNext(), JobRunResult.done);
    expect(jsonDecode((await s.q("SELECT value_json FROM settings WHERE name='person_info_seen:乔宁'")).single['value_json'] as String), [keys.last, 'other', 'card:$card']);
  });

  test('人物模型无密钥不发请求，每日20次请求预占满后不发请求', () async {
    await publish('乔宁在海城大学读研。');
    final ctx = (await readPersonInfoContext(s, '乔宁'))!, http = InfoHttp();
    addTearDown(http.close);
    final missing =
        await PersonInfoPlanner(
          http,
          base: 'https://example.test/v1',
          key: '',
          model: 'test',
        ).plan(
          ctx.input,
          beforeRequest: () async {
            throw StateError('must not reserve');
          },
        );
    expect(missing.error, ProviderErrorKind.auth);
    expect(http.calls, 0);
    await s.x(
      "INSERT INTO settings(name,value_json) VALUES ('person_info_requests:2026-11-19','20')",
    );
    final result =
        await PersonInfoPlanner(
          http,
          base: 'https://example.test/v1',
          key: 'test',
          model: 'test',
        ).plan(
          ctx.input,
          beforeRequest: () async {
            if (!await s.tx(() => reservePersonInfoRequest(s))) {
              throw PersonInfoQuota();
            }
          },
        );
    expect(result.quota, isTrue);
    expect(http.calls, 0);
  });

  test('同一条目不重复计数，共现团至少三人两两两次，默认命名；接受和不用均可撤销', () async {
    expect(
      personGroupCliques({
        'one': {'A', 'B', 'C'},
      }),
      isEmpty,
    );
    expect(
      personGroupCliques({
        'one': {'A', 'B', 'C'},
        'two': {'A', 'B', 'C'},
      }),
      [
        ['A', 'B', 'C'],
      ],
    );
    await cooccur();
    expect(await suggestGroups(planner: FailingGroupName()), 1);
    expect(asked, '2026-05-24..2026-11-19', reason: '最近 180 天');
    final suggestion = (await readGroupSuggestions(s)).single;
    expect(suggestion.name, '常一起的人');
    expect(suggestion.personIds, hasLength(3));
    expect(await suggestGroups(), 0);
    final accepted = await people.acceptGroupSuggestion(
      suggestion.id,
      name: '论文伙伴',
      personIds: suggestion.personIds.take(2).toList(),
    );
    expect((await readGroups(s)).single.members, 2);
    expect(await readGroupSuggestions(s), isEmpty);
    await UndoCommands(s).undo(accepted);
    expect(await readGroups(s), isEmpty);
    expect((await readGroupSuggestions(s)).single.id, suggestion.id);
    expect(
      (await readGroupSuggestions(s)).single.personIds,
      suggestion.personIds,
    );
    final dismissed = await people.dismissGroupSuggestion(suggestion.id);
    expect(await readGroupSuggestions(s), isEmpty);
    await UndoCommands(s).undo(dismissed);
    expect((await readGroupSuggestions(s)).single.id, suggestion.id);
  });

  test('已有组覆盖候选成员80%时跳过', () async {
    await cooccur(five: true);
    await people.createGroup('已经有的组', personIds: ['乔宁', '许岚', '陆青', '林晓']);
    expect(await suggestGroups(), 0);
    expect(await readGroupSuggestions(s), isEmpty);
  });

  test('分组不用后成员集合90天内冷却，91天后可再生成', () async {
    await cooccur();
    await suggestGroups();
    final old = (await readGroupSuggestions(s)).single;
    await people.dismissGroupSuggestion(old.id);
    clock.advance(const Duration(days: 90));
    expect(await suggestGroups(), 0);
    clock.advance(const Duration(days: 1));
    expect(await suggestGroups(), 1);
    expect((await readGroupSuggestions(s)).single.id, isNot(old.id));
  });
}
