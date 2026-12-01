import 'dart:async';
import 'dart:convert';

import 'package:drift/native.dart';
import 'package:test/test.dart';
import 'package:timezone/data/latest.dart' as tzdata;
import 'package:zizhuan_core/infra/src/ai/clients.dart';
import 'package:zizhuan_core/infra/src/ai/envelope.dart';
import 'package:zizhuan_core/legacy/extraction/src/ai/extract_v3_assets.dart';
import 'package:zizhuan_core/people/src/ai/person_decider.dart';
import 'package:zizhuan_core/cards/src/cards.dart';
import 'package:zizhuan_core/people/src/domain/identity.dart' show pendingPersonKey;
import 'package:zizhuan_core/people/src/commands/people.dart';
import 'package:zizhuan_core/legacy/extraction/src/corrections/undo.dart';
import 'package:zizhuan_core/base/src/clock.dart';
import 'package:zizhuan_core/base/src/ids.dart';
import 'package:zizhuan_core/infra/src/db/database.dart';
import 'package:zizhuan_core/people/src/pipeline/person_resolution_context.dart';
import 'package:zizhuan_core/legacy/extraction/src/pipeline/runner.dart';
import 'package:zizhuan_core/infra/src/db/store.dart';
import 'package:zizhuan_core/legacy/extraction/src/projection/rebuild.dart';

import '../legacy/extraction/pipeline_test.dart' show FakeExtractor;
import 'people_test.dart' show extraction, person, mention;
import 'package:zizhuan_core/infra/src/jobs/job_queue.dart';
import 'package:zizhuan_core/infra/src/ai/decision.dart';
import 'package:zizhuan_core/infra/src/calibration/calibration.dart';
import 'package:zizhuan_core/assembly/assembly.dart';
import '../support/convert_check.dart';

class FakePersonDecider implements PersonDecider {
  final questions = <PersonQuestion>[];
  PersonDecision answer = (choice: 'B', p: .94, confidence: .94);
  ProviderErrorKind? error;
  Future<void> Function()? after;
  @override
  Future<Map<String, PersonDecision>> choose(
    List<PersonQuestion> batch, {
    required BeforeDecisionRequest beforeRequest,
  }) async {
    await beforeRequest();
    questions.addAll(batch);
    if (error != null) throw DecisionError(error!);
    final callback = after;
    after = null;
    if (callback != null) await callback();
    return {for (final q in batch) q.pendingKey: answer};
  }
}

class PersonHttp extends ModelHttp {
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
    final data = body as Map, questions = data['questions'] as Map;
    expect(uri.path, endsWith('/@cf/cloudflare/clef'));
    expect(questions.length, lessThanOrEqualTo(20));
    for (final q in questions.values) {
      expect(
        (q as Map)['instructions'] as String,
        isNot(matches(RegExp(r'[\u4e00-\u9fff]'))),
      );
      expect(q['instructions'], contains('`entries['));
    }
    return HttpOutcome(200, {
      'success': true,
      'result': {
        'answers': {
          for (final e in questions.entries)
            e.key: {
              'choice': 'B',
              'confidence': .94,
              'probabilities': {
                for (final k in ((e.value as Map)['criteria'] as Map).keys)
                  k: k == 'B' ? .94 : .06 / 4,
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
  late CardCommands cards;
  late PeopleCommands people;
  late FakeExtractor fx;
  late FakePersonDecider decider;
  late Runner runner;
  setUp(() {
    db = assembledDb(NativeDatabase.memory());
    s = assembledStore(
      db,
      FakeClock(DateTime.utc(2026, 11, 19, 12).millisecondsSinceEpoch),
      newId: sequentialIds('person-resolution'),
    );
    cards = cardCommands(s);
    people = peopleCommands(s);
    fx = FakeExtractor();
    decider = FakePersonDecider();
    runner = Runner(s, fx, extractV3Schema, personDecider: decider);
  });
  tearDown(() => db.close());
  tearDown(() => checkPeopleConversion(s)); // 第 5 步对拍；后注册的先执行，在关库之前
  Future<void> add(
    String id,
    String name, {
    bool archived = false,
    bool self = false,
    String? merged,
  }) => s.x(
    'INSERT INTO people(id,display_name,palette_id,confirmed_utc_ms,archived_utc_ms,is_self,merged_into) VALUES (?,?,0,?,?,?,?)',
    [id, name, s.now, archived ? s.now : null, self ? 1 : 0, merged],
  );
  Future<String> publish(String alias, {String? text}) async {
    final content = text ?? '$alias陪我去医院。',
        card = await cards.writeCard(content);
    fx.script.add(
      (_) => (
        error: null,
        raw: extraction(
          content,
          [person('p', alias)],
          [
            [mention('p')],
          ],
        ),
      ),
    );
    expect(await runner.runNext(), RunResult.done);
    return card;
  }

  Future<Row> pending(String card) async => (await s.q(
    "SELECT * FROM pending_confirmations WHERE card_id=? AND kind IN ('new_person','person_choice')",
    [card],
  )).single;
  Future<String> key(String card) async =>
      ((jsonDecode((await pending(card))['payload_json'] as String)
              as Map)['pending_person_key']
          as String);
  Future<void> process() async {
    expect(await runner.runPeopleNext(), JobRunResult.done);
  }

  test('晓萌预选林晓萌，不绑定、不写拒绝；读取可按pendingKey筛选且阈值为0.85', () async {
    await add('p', '林晓萌');
    final card = await publish('晓萌'), k = await key(card);
    expect(personResolutionThreshold, .85);
    await process();
    expect((await readPersonResolutionHints(s, pendingKeys: [k]))[k], (
      kind: 'preselect',
      personId: 'p',
      p: .94,
    ));
    expect((await pending(card))['state'], 'open');
    expect(await s.q('SELECT * FROM user_overrides'), isEmpty);
    expect(await s.q('SELECT * FROM rejection_rules'), isEmpty);
    expect(
      (await s.q('SELECT person_id FROM card_people')).single['person_id'],
      isNull,
    );
    expect(
      await readPersonResolutionHints(s, pendingKeys: ['missing']),
      isEmpty,
    );
    expect(
      await s.q('SELECT * FROM calibration_examples'),
      isEmpty,
      reason: '未确认不算正确样本',
    );
  });
  test('原文与已有显示名完全相同但尚无别名时也可建议预选，不能自动绑定', () async {
    await add('p', '林晓萌');
    final card = await publish('林晓萌');
    await process();
    expect(
      (await readPersonResolutionHints(s))[await key(card)]!.personId,
      'p',
    );
    expect(
      (await s.q('SELECT person_id FROM card_people')).single['person_id'],
      isNull,
    );
  });
  test('单字昵称可作包含候选，单独一个姓仍不能触发认人', () async {
    await add('p', '林晓萌');
    final surname = await publish('林');
    expect(await readPersonResolutionContext(s, await key(surname)), isNull);
    final nickname = await publish('萌'),
        ctx = (await readPersonResolutionContext(s, await key(nickname)))!;
    expect(ctx.question.candidates.single.id, 'p');
    await process();
    expect(
      (await readPersonResolutionHints(s))[await key(nickname)]!.personId,
      'p',
    );
  });
  test('同姓不同名不触发；候选排除我、归档、合并人物，多个精确别名先于包含和最近交集', () async {
    await add('p', '林晓萌');
    final unrelated = await publish('林晓岚');
    expect(await readPersonResolutionContext(s, await key(unrelated)), isNull);
    await add('self', '林晓萌', self: true);
    await add('archive', '林晓萌', archived: true);
    await add('merged', '林晓萌', merged: 'p');
    await add('a', '乔宁');
    await add('b', '陆青');
    for (final id in ['a', 'b']) {
      await s.x(
        "INSERT INTO person_aliases(id,person_id,alias,alias_norm,source,created_utc_ms) VALUES (?,?, '晓萌','晓萌','user',?)",
        ['alias-$id', id, s.now],
      );
    }
    final card = await publish('晓萌'),
        ctx = (await readPersonResolutionContext(s, await key(card)))!;
    expect(ctx.question.candidates.take(2).map((c) => c.id), ['a', 'b']);
    expect(ctx.question.candidates.last.id, 'p');
    expect(
      ctx.question.candidates.map((c) => c.id),
      isNot(anyOf(contains('self'), contains('archive'), contains('merged'))),
    );
  });
  test('泛指中介/医生仅折叠，具体医生即使被模型误判折叠也仍可确认', () async {
    decider.answer = (choice: 'G', p: .96, confidence: .95);
    for (final alias in ['中介', '医生']) {
      decider.answer = (
        choice: 'G',
        p: alias == '医生' ? .8422 : .96,
        confidence: .65,
      );
      final card = await publish(
        alias,
        text: alias == '医生' ? '医生让我复查。' : '中介一般收取服务费。',
      );
      await process();
      expect(
        (await readPersonResolutionHints(s))[await key(card)]!.kind,
        'fold',
      );
      expect((await pending(card))['state'], 'open');
      expect(
        await s.q("SELECT * FROM rejection_rules WHERE kind='not_a_person'"),
        isEmpty,
      );
    }
    final p = (await s.q(
      "SELECT * FROM pending_confirmations WHERE state='open' ORDER BY rowid DESC LIMIT 1",
    )).single;
    await people.confirmPerson(
      p['id'] as String,
      const NewPerson(remember: false),
      generation: p['generation'] as int,
    );
    expect(
      (await s.q("SELECT COUNT(*) AS n FROM people WHERE is_self=0"))
          .single['n'],
      1,
    );
  });
  test('具体未具名选择A、低概率与不确定不写建议，仍保留open确认面板', () async {
    for (final answer in [
      (choice: 'A', p: .95, confidence: .9),
      (choice: 'I', p: .9, confidence: .9),
    ]) {
      decider.answer = answer;
      final card = await publish('医生', text: '医生让我复查。');
      await process();
      expect((await pending(card))['state'], 'open');
    }
    await add('low', '林晓萌');
    decider.answer = (choice: 'B', p: .84, confidence: .8);
    await publish('晓萌');
    await process();
    expect(await readPersonResolutionHints(s), isEmpty);
  });
  for (final action in ['confirm', 'reject', 'undo']) {
    test('迟到结果：人工$action后丢弃，确认与撤销始终优先', () async {
      await add('p', '林晓萌');
      final card = await publish('晓萌'), p = await pending(card);
      decider.after = () async {
        final result = await people.confirmPerson(
          p['id'] as String,
          action == 'reject'
              ? const NotAPerson()
              : const ExistingPerson('p', remember: false),
          generation: p['generation'] as int,
        );
        if (action == 'undo') await UndoCommands(s).undo(result.commandId);
      };
      expect(await runner.runPeopleNext(), JobRunResult.superseded);
      expect(await s.q('SELECT * FROM person_resolution_suggestions'), isEmpty);
      if (action == 'undo') expect((await pending(card))['state'], 'open');
    });
  }
  test('无注入或空凭据不请求；唤醒后完成；失败重试不写建议，不阻塞确认', () async {
    await add('p', '林晓萌');
    final card = await publish('晓萌');
    final offline = Runner(s, fx, extractV3Schema);
    expect(await offline.runPeopleNext(), JobRunResult.waiting);
    final http = PersonHttp();
    addTearDown(http.close);
    expect(await runner.wakePeople(), 1);
    final empty = Runner(
      s,
      fx,
      extractV3Schema,
      personDecider: ClefPersonDecider(
        CloudflareAi(http, account: 'a', token: ''),
      ),
    );
    expect(await empty.runPeopleNext(), JobRunResult.waiting);
    expect(http.calls, 0);
    expect(await runner.wakePeople(), 1);
    decider.error = ProviderErrorKind.unavailable;
    expect(await runner.runPeopleNext(), JobRunResult.retry);
    expect(await readPersonResolutionHints(s), isEmpty);
    expect((await pending(card))['state'], 'open');
    (s.clock as FakeClock).advance(const Duration(seconds: 30));
    decider.error = null;
    await process();
  });
  test('重复排队去重，重建/新run同上下文保留建议；改候选或人工撤销后旧建议失效', () async {
    await add('p', '林晓萌');
    final card = await publish('晓萌'), k = await key(card);
    await process();
    final before = await s.q('SELECT * FROM person_resolution_suggestions');
    expect(await enqueuePeopleResolutions(s, cardId: card), 0);
    await s.tx(() => rebuildProjection(s, card));
    expect(await readPersonResolutionHints(s), isNotEmpty);
    await cards.reanalyze(card);
    fx.script.add(
      (text) => (
        error: null,
        raw: extraction(
          text,
          [person('p', '晓萌')],
          [
            [mention('p')],
          ],
        ),
      ),
    );
    expect(await runner.runNext(), RunResult.done);
    expect(await readPersonResolutionHints(s), isNotEmpty);
    expect(await s.q('SELECT * FROM person_resolution_suggestions'), before);
    expect(decider.questions, hasLength(1));
    final p = await pending(card),
        confirmed = await people.confirmPerson(
          p['id'] as String,
          const ExistingPerson('p', remember: false),
          generation: p['generation'] as int,
        );
    await UndoCommands(s).undo(confirmed.commandId);
    expect(await readPersonResolutionHints(s, pendingKeys: [k]), isEmpty);
  });
  test('候选最多5个且去重；同姓候选必须有本句共同人物的历史上下文才排在近期交集之前', () async {
    await add('p', '王晨');
    await add('q', '乔宁');
    for (final item in [('p', '王晨'), ('q', '乔宁')]) {
      await s.x(
        "INSERT INTO person_aliases(id,person_id,alias,alias_norm,source,created_utc_ms) VALUES (?,?,?,?,'user',?)",
        ['alias-${item.$1}', item.$1, item.$2, item.$2, s.now],
      );
    }
    Future<String> together(String alias) async {
      final text = '$alias和乔宁讨论资料。', card = await cards.writeCard(text);
      fx.script.add(
        (_) => (
          error: null,
          raw: extraction(
            text,
            [person('a', alias), person('b', '乔宁')],
            [
              [mention('a'), mention('b')],
            ],
          ),
        ),
      );
      expect(await runner.runNext(), RunResult.done);
      return card;
    }

    await together('王晨');
    final card = await together('小王老师');
    final ctx = (await readPersonResolutionContext(s, await key(card)))!;
    expect(ctx.question.candidates.first.id, 'p');
    expect(ctx.question.candidates.first.evidence, contains('Shared events'));
    for (var i = 0; i < 6; i++) {
      await add('partial$i', ['林晓萌', '许晓萌', '陈晓萌', '周晓萌', '乔晓萌', '陆晓萌'][i]);
    }
    final another = await publish('晓萌'),
        limited = (await readPersonResolutionContext(s, await key(another)))!;
    expect(limited.question.candidates, hasLength(5));
    expect(limited.question.candidates.map((c) => c.id).toSet(), hasLength(5));
  });
  test('候选归档或卡片删除后读取不返回过期预选，恢复不会绑定任何人', () async {
    await add('p', '林晓萌');
    final card = await publish('晓萌');
    await process();
    await s.x('UPDATE people SET archived_utc_ms=? WHERE id=?', [s.now, 'p']);
    expect(await readPersonResolutionHints(s), isEmpty);
    await s.x('UPDATE people SET archived_utc_ms=NULL WHERE id=?', ['p']);
    expect(await readPersonResolutionHints(s), isNotEmpty);
    await cards.deleteCard(card);
    expect(await readPersonResolutionHints(s), isEmpty);
    await cards.restoreCard(card);
    expect(
      (await s.q('SELECT person_id FROM card_people')).single['person_id'],
      isNull,
    );
  });

  test('跨卡确认全局别名后撤销，旧在途结果也必须丢弃', () async {
    await add('p', '林晓萌');
    final a = await publish('晓萌'), b = await publish('晓萌');
    decider.after = () async {
      final p = await pending(b),
          confirmed = await people.confirmPerson(
            p['id'] as String,
            const ExistingPerson('p'),
            generation: p['generation'] as int,
          );
      await UndoCommands(s).undo(confirmed.commandId);
    };
    expect(await runner.runPeopleNext(), JobRunResult.superseded);
    expect((await pending(a))['state'], 'open');
    expect(await readPersonResolutionHints(s), isEmpty);
  });
  test('用户确认与预选不同必记correction，模型选择是JSON，一次撤销撤回样本', () async {
    await add('p', '林晓萌');
    final card = await publish('晓萌');
    await process();
    final p = await pending(card);
    final confirmed = await people.confirmPerson(
      p['id'] as String,
      const NewPerson(name: '另一个晓萌', remember: false),
      generation: p['generation'] as int,
    );
    final stats = await readCalibrationStats(s);
    expect(stats.corrections, 1);
    expect(stats.audits, 0);
    final row = (await s.q(
      "SELECT * FROM calibration_examples WHERE task='person_resolve'",
    )).single;
    expect(
      jsonDecode(row['model_choice'] as String),
      allOf(
        containsPair('pending', await key(card)),
        containsPair('person', 'p'),
        containsPair('choice', 'B'),
      ),
    );
    await UndoCommands(s).undo(confirmed.commandId);
    expect((await readCalibrationStats(s)).total, 0);
    expect((await pending(card))['state'], 'open');
  });
  for (final hit in [true, false]) {
    test('一致确认仅按1/20抽检（命中=$hit），确认前不计正确，撤销后样本归零', () async {
      // 挑选确定性的 UUID 替身作为输入，真实运行抽检函数，而不是让假模型伪造样本。
      String prefix = '';
      for (var i = 0; ; i++) {
        prefix = 'audit$i-';
        final cardId = '${prefix}1',
            runId = '${prefix}4',
            k = pendingPersonKey(cardId, '晓萌', '');
        if (shouldAuditCalibration(cardId, k, 'person_resolve', runId) == hit) {
          break;
        }
      }
      s = assembledStore(db, s.clock, newId: sequentialIds(prefix));
      cards = cardCommands(s);
      people = peopleCommands(s);
      fx = FakeExtractor();
      decider = FakePersonDecider();
      runner = Runner(s, fx, extractV3Schema, personDecider: decider);
      await add('p', '林晓萌');
      final card = await publish('晓萌');
      await process();
      expect((await readCalibrationStats(s)).total, 0);
      final p = await pending(card),
          confirmed = await people.confirmPerson(
            p['id'] as String,
            const ExistingPerson('p', remember: false),
            generation: p['generation'] as int,
          );
      final stats = await readCalibrationStats(s);
      expect(stats.corrections, 0);
      expect(stats.audits, hit ? 1 : 0);
      if (hit) expect(stats.buckets.single.accuracy, 1.0);
      await UndoCommands(s).undo(confirmed.commandId);
      expect((await readCalibrationStats(s)).total, 0);
    });
  }

  test('不一致即使命中抽检也只记一条纠正，不增加random_audit，撤销一并恢复', () async {
    String prefix = '';
    for (var i = 0; ; i++) {
      prefix = 'wrong-audit$i-';
      final cardId = '${prefix}1',
          runId = '${prefix}4',
          k = pendingPersonKey(cardId, '晓萌', '');
      if (shouldAuditCalibration(cardId, k, 'person_resolve', runId)) break;
    }
    s = assembledStore(db, s.clock, newId: sequentialIds(prefix));
    cards = cardCommands(s);
    people = peopleCommands(s);
    fx = FakeExtractor();
    decider = FakePersonDecider();
    runner = Runner(s, fx, extractV3Schema, personDecider: decider);
    await add('p', '林晓萌');
    final card = await publish('晓萌');
    await process();
    final p = await pending(card);
    final command = await people.confirmPerson(
      p['id'] as String,
      const NewPerson(name: '另一个晓萌', remember: false),
      generation: p['generation'] as int,
    );
    final stats = await readCalibrationStats(s);
    expect(stats.corrections, 1);
    expect(stats.audits, 0);
    expect(stats.buckets.single.accuracy, isNull);
    await UndoCommands(s).undo(command.commandId);
    expect((await readCalibrationStats(s)).total, 0);
  });

  test('clef合同接口每批≤20、英文路径与A/B–F/G/H/I选项，按实际批次预占', () async {
    final http = PersonHttp();
    addTearDown(http.close);
    final real = ClefPersonDecider(
      CloudflareAi(http, account: 'a', token: 't'),
    );
    final questions = [
      for (var i = 0; i < 21; i++)
        (
          pendingKey: 'k$i',
          surface: '晓萌',
          descriptor: '',
          sentences: ['晓萌陪我。'],
          candidates: <PersonCandidate>[
            (id: 'p', name: '林晓萌', aliases: [], evidence: 'Name match'),
          ],
        ),
    ];
    var calls = 0;
    final answers = await real.choose(
      questions,
      beforeRequest: () async {
        calls++;
      },
    );
    expect(answers, hasLength(21));
    expect(calls, 2);
    expect(http.calls, 2);
  });
}
