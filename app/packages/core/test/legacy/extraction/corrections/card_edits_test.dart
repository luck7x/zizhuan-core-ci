import 'dart:convert';
import 'dart:io';

import 'package:drift/native.dart';
import 'package:test/test.dart';
import 'package:timezone/data/latest.dart' as tzdata;
import 'package:zizhuan_core/infra/src/ai/clients.dart';
import 'package:zizhuan_core/legacy/extraction/src/ai/edit_v1_assets.dart';
import 'package:zizhuan_core/legacy/extraction/src/ai/extract_v3_assets.dart';
import 'package:zizhuan_core/infra/src/ai/model_config.dart';
import 'package:zizhuan_core/legacy/extraction/src/corrections/corrections.dart';
import 'package:zizhuan_core/legacy/threads/src/commands/threads.dart';
import 'package:zizhuan_core/legacy/extraction/src/corrections/undo.dart';
import 'package:zizhuan_core/base/src/clock.dart';
import 'package:zizhuan_core/base/src/ids.dart';
import 'package:zizhuan_core/infra/src/db/database.dart';
import 'package:zizhuan_core/legacy/extraction/src/pipeline/runner.dart';
import 'package:zizhuan_core/infra/src/db/store.dart';

import '../pipeline_test.dart' show FakeExtractor, fakeV3;
import 'package:zizhuan_core/infra/src/commands/command_log.dart';
import 'package:zizhuan_core/assembly/assembly.dart';

class FakePlanner extends CardEditPlanner {
  FakePlanner(super.http, this.raw)
    : super(base: 'https://example.test/v1', key: 'test', model: 'test');
  final Object? raw;
  @override
  Future<CardEditOutcome> plan(CardEditContext ctx, String instruction) async =>
      CardEditOutcome(raw: raw);
}

class EditHttp extends ModelHttp {
  int calls = 0;
  Map? body;
  @override
  Future<HttpOutcome> postJson(
    Uri uri,
    String bearer,
    Object body, {
    Duration total = const Duration(seconds: 30),
    Map<String, String> headers = const {},
  }) async {
    calls++;
    this.body = body as Map;
    expect(uri.toString(), 'https://example.test/v1/chat/completions');
    expect(bearer, 'test');
    return HttpOutcome(200, {
      'choices': [
        {
          'finish_reason': 'stop',
          'message': {
            'content': jsonEncode({'ops': [], 'reply': '无需修改'}),
          },
        },
      ],
    }, Duration.zero);
  }
}

Future<String> seedEditCard(
  Store s,
  String text, {
  bool combine = false,
}) async {
  final fx = FakeExtractor();
  fx.script.add((content) {
    final raw = fakeV3(content);
    if (combine) {
      raw['segments'] = [
        {'text': content},
      ];
      raw['events'] = [
        {
          ...(raw['events'] as List).first as Map,
          'summary': '开题和找实习',
          'mentions': [],
          'time_mentions': [],
        },
      ];
    }
    final people = <Map>[];
    for (final name in ['林晓', '乔宁']) {
      if (content.contains(name)) {
        people.add({
          'ref': 'p${people.length + 1}',
          'surface': name,
          'descriptor': '',
        });
      }
    }
    raw['people'] = people;
    for (final event in (raw['events'] as List).cast<Map>()) {
      final part =
          ((raw['segments'] as List)[event['segment'] as int] as Map)['text']
              as String;
      event['summary'] = part.replaceAll(RegExp(r'[。！]$'), '');
      event['mentions'] = [
        for (final person in people)
          if (part.contains(person['surface'] as String))
            {'person': person['ref'], 'role': 'participant'},
      ];
    }
    return (error: null, raw: raw);
  });
  final card = await cardCommands(s).writeCard(text);
  expect(await Runner(s, fx, extractV3Schema).runNext(), RunResult.done);
  return card;
}

void main() {
  setUpAll(tzdata.initializeTimeZones);
  late AppDb db;
  late Store s;
  late CorrectionCommands corrections;
  late ModelHttp http;
  setUp(() {
    db = assembledDb(NativeDatabase.memory());
    s = assembledStore(
      db,
      FakeClock(DateTime.utc(2026, 11, 19, 12).millisecondsSinceEpoch),
      newId: sequentialIds('edit'),
    );
    corrections = CorrectionCommands(s);
    http = ModelHttp();
  });
  tearDown(() async {
    http.close();
    await db.close();
  });
  Future<CardEditProposal> propose(String card, List<Map> ops) =>
      proposeCardEdit(
        s,
        FakePlanner(http, {'ops': ops, 'reply': '已拟好修改'}),
        card,
        '按方案修改',
      );
  Future<List<Row>> events(String card) =>
      s.q('SELECT * FROM events WHERE card_id=? ORDER BY ordinal', [card]);
  Future<List<Row>> projection(String card) async => [
    ...await s.q(
      'SELECT event_key,summary,tense,occurrence_date,occurs_status,occurs_source,span_start,span_end FROM events WHERE card_id=? ORDER BY ordinal',
      [card],
    ),
    ...await s.q(
      'SELECT e.ordinal,m.surface,m.role,m.person_id,m.pending_key AS pending_person_key FROM card_people m JOIN events e ON e.event_key=m.evidence_key WHERE e.card_id=? ORDER BY e.ordinal,m.surface',
      [card],
    ),
    ...await s.q(
      "SELECT event_key,thread_id,state,via FROM thread_event_links WHERE state='linked' ORDER BY event_key,thread_id",
    ),
  ];
  Future<void> oneCommand(String command) async {
    expect(
      (await s.q('SELECT kind FROM command_log WHERE id=?', [
        command,
      ])).single['kind'],
      'applyCardEdit',
    );
    expect(
      (await s.q(
        'SELECT DISTINCT origin_command_id FROM (SELECT origin_command_id FROM user_overrides UNION ALL SELECT origin_command_id FROM card_person_overrides) WHERE origin_command_id=?',
        [command],
      )).single['origin_command_id'],
      command,
    );
  }

  test('AI结构方案：不同事件拆分与合并共用一个命令，一次撤销恢复身份与投影', () async {
    const first = '开题，找实习。';
    final card = await seedEditCard(s, '$first手指划伤。去诊所包扎。');
    final before = await projection(card),
        keys = (await events(card)).map((e) => e['event_key']).toList();
    final p = await propose(card, [
      {
        'op': 'split',
        'event': 'E1',
        'fragments': ['开题，', '找实习。'],
      },
      {
        'op': 'merge',
        'events': ['E2', 'E3'],
      },
    ]);
    expect(p.problems, isEmpty);
    expect(p.lines, hasLength(2));
    final command = await corrections.applyCardEdit(p);
    await oneCommand(command);
    expect(await s.q('SELECT * FROM command_log'), hasLength(1));
    final now = await events(card);
    expect(now, hasLength(3));
    expect(now.first['event_key'], keys.first);
    expect(now.last['event_key'], keys[1]);
    await UndoCommands(s).undo(command);
    expect(await projection(card), before);
  });

  test('AI字段方案：摘要、时态、时间一起生效并一次撤销', () async {
    final card = await seedEditCard(s, '找实习。'), before = await projection(card);
    final p = await propose(card, [
      {'op': 'summary', 'event': 'E1', 'text': '求职准备'},
      {'op': 'tense', 'event': 'E1', 'tense': 'ongoing'},
      {
        'op': 'time',
        'event': 'E1',
        'date': '2026-11-18',
        'precision': 'hour',
        'start_min': 600,
      },
    ]);
    expect(p.lines.last,contains('2026-11-18 10:00 至 2026-11-18 11:00'));
    final command = await corrections.applyCardEdit(p);
    await oneCommand(command);
    expect(
      (await events(card)).single,
      allOf(
        containsPair('summary', '求职准备'),
        containsPair('tense', 'ongoing'),
        containsPair('occurrence_date', '2026-11-18'),
        containsPair('occurs_source', 'user'),
      ),
    );
    await UndoCommands(s).undo(command);
    expect(await projection(card), before);
  });

  test('AI人物方案：去掉、改角色、补已确认人物一并可撤销', () async {
    final card = await seedEditCard(s, '林晓谈开题。林晓陪我去医院。找实习。');
    await s.x(
      "INSERT INTO people(id,display_name,palette_id,confirmed_utc_ms) VALUES ('confirmed-person','乔宁',0,?)",
      [s.now],
    );
    final before = await projection(card),
        ctx = await readCardEditContext(s, card);
    final lin = ctx.people.singleWhere((p) => p['name'] == '林晓')['ref'],
        qiao = ctx.people.singleWhere((p) => p['name'] == '乔宁')['ref'];
    final p = await propose(card, [
      {'op': 'mention_remove', 'event': 'E1', 'person': lin},
      {'op': 'mention_role', 'event': 'E2', 'person': lin, 'role': 'mentioned'},
      {
        'op': 'mention_add',
        'event': 'E3',
        'person': qiao,
        'role': 'participant',
      },
    ]);
    final command = await corrections.applyCardEdit(p);
    await oneCommand(command);
    final rows = await s.q(
      'SELECT e.ordinal,m.role,m.person_id FROM card_people m JOIN events e ON e.event_key=m.evidence_key ORDER BY e.ordinal',
    );
    expect(rows.map((r) => r['ordinal']), [1, 2]);
    expect(rows.first['role'], 'mentioned');
    expect(rows.last['person_id'], 'confirmed-person');
    await UndoCommands(s).undo(command);
    expect(await projection(card), before);
  });

  test('AI归属方案：移出与归入共用人工覆盖，一次撤销原归属回来', () async {
    final card = await seedEditCard(s, '写开题。找实习。'), threads = ThreadCommands(s);
    final a = await threads.createThread('课题'),
        b = await threads.createThread('找工作');
    await threads.linkThread(
      (await events(card)).first['event_key'] as String,
      a,
    );
    final before = await projection(card),
        ctx = await readCardEditContext(s, card),
        ref = ctx.threads.singleWhere((t) => t['id'] == b)['ref'];
    final p = await propose(card, [
      {'op': 'unlink_thread', 'event': 'E1'},
      {'op': 'link_thread', 'event': 'E2', 'thread': ref},
    ]);
    final command = await corrections.applyCardEdit(p);
    await oneCommand(command);
    expect(
      (await s.q(
        "SELECT thread_id FROM thread_event_links WHERE state='linked'",
      )).single['thread_id'],
      b,
    );
    await UndoCommands(s).undo(command);
    expect(await projection(card), before);
  });

  test('AI建线方案：两条线一起创建和手动归入，一次撤销均归档且撤回链接', () async {
    final card = await seedEditCard(s, '写开题。找实习。'),
        before = await projection(card);
    final p = await propose(card, [
      {'op': 'create_thread', 'event': 'E1', 'title': '准备开题'},
      {'op': 'create_thread', 'event': 'E2', 'title': '找工作'},
    ]);
    final command = await corrections.applyCardEdit(p);
    await oneCommand(command);
    expect(await s.q('SELECT * FROM command_log'), hasLength(1));
    expect(
      await s.q(
        "SELECT * FROM thread_event_links WHERE state='linked' AND via='manual'",
      ),
      hasLength(2),
    );
    await UndoCommands(s).undo(command);
    expect(await projection(card), before);
    expect(
      await s.q('SELECT * FROM threads WHERE archived_utc_ms IS NULL'),
      isEmpty,
    );
    expect(
      await s.q('SELECT * FROM threads WHERE archived_utc_ms IS NOT NULL'),
      hasLength(2),
    );
  });

  test('片段拼不回原文只丢弃该项，保留其它有效修改并给中文原因', () async {
    final card = await seedEditCard(s, '开题，找实习。吃饭。');
    final p = await propose(card, [
      {
        'op': 'split',
        'event': 'E1',
        'fragments': ['开题', '找实习'],
      },
      {'op': 'tense', 'event': 'E2', 'tense': 'ongoing'},
    ]);
    expect(p.ops.map((o) => o.op), ['tense']);
    expect(p.problems.single, contains('逐字拼回'));
    expect(p.reply, '已拟好修改');
  });

  test('结构与同事件其它操作冲突时双方丢弃，不影响其它事件', () async {
    final card = await seedEditCard(s, '开题，找实习。吃饭。');
    final p = await propose(card, [
      {
        'op': 'split',
        'event': 'E1',
        'fragments': ['开题，', '找实习。'],
      },
      {'op': 'summary', 'event': 'E1', 'text': '摘要'},
      {'op': 'tense', 'event': 'E2', 'tense': 'ongoing'},
    ]);
    expect(p.ops.map((o) => o.op), ['tense']);
    expect(p.problems.single, contains('冲突'));
  });

  test('方案生成后编辑卡片，确认时stale且不写任何命令或覆盖', () async {
    final card = await seedEditCard(s, '找实习。'),
        p = await propose(card, [
          {'op': 'tense', 'event': 'E1', 'tense': 'ongoing'},
        ]);
    expect(p.ops,hasLength(1));
    await cardCommands(s).editCard(card, '找实习有了进展。', expectedRevision: 1);
    final before = jsonEncode([
      await s.q('SELECT * FROM command_log'),
      await s.q('SELECT * FROM user_overrides'),
      await s.q('SELECT * FROM card_person_overrides'),
      await events(card),
    ]);
    await expectLater(
      corrections.applyCardEdit(p),
      throwsA(
        isA<CommandRejected>().having((e) => e.reason, 'reason', 'stale'),
      ),
    );
    expect(
      jsonEncode([
        await s.q('SELECT * FROM command_log'),
        await s.q('SELECT * FROM user_overrides'),
        await s.q('SELECT * FROM card_person_overrides'),
        await events(card),
      ]),
      before,
    );
  });

  test('局部上下文与edit_v1正式资产一致，strict请求不带真实id/key，无密钥不发请求', () async {
    expect(editV1PromptVersion,'edit_v1_proposal2');
    final card = await seedEditCard(s, '林晓陪我去医院。');
    final event = (await events(card)).single;
    await corrections.overrideEventTime(
      card,
      event['event_key'] as String,
      (date: '2026-11-18', precision: 'hour', startMin: 600, endMin: null),
      expectedRevision: 1,
      expectedRunId: event['source_run_id'] as String,
    );
    final ctx = await readCardEditContext(s, card), http = EditHttp();
    expect(ctx.events.single['time'], '2026年11月18日 10:00至11:00（用户指定）');
    expect(ctx.inputTime,'2026-11-19T20:00:00+08:00 (Asia/Shanghai)');
    addTearDown(http.close);
    expect(
      editV1Prompt,
      File('../../../lab/model-contract/edit_v1.prompt.md').readAsStringSync(),
    );
    expect(
      editV1Schema,
      jsonDecode(
        File('../../../lab/model-contract/edit_v1.schema.json')
            .readAsStringSync(),
      ),
    );
    final planner = CardEditPlanner(
      http,
      base: 'https://example.test/v1/',
      key: 'test',
      model: 'test',
    );
    expect((await planner.plan(ctx, '改一下')).problem, isNull);
    final sent = jsonEncode(http.body);
    expect(sent, isNot(contains(card)));
    expect(sent, isNot(contains(ctx.events.first['event_key'] as String)));
    expect(
      ((http.body!['response_format'] as Map)['json_schema'] as Map)['name'],
      editV1PromptVersion,
    );
    expect(http.body!['temperature'], 0);
    final empty = await proposeCardEdit(
      s,
      CardEditPlanner(
        http,
        base: 'https://example.test/v1',
        key: '',
        model: 'test',
      ),
      card,
      '修改',
    );
    expect(empty.ops, isEmpty);
    expect(empty.problems.single, contains('密钥'));
    expect(http.calls, 1);
  });

  test('非法枚举日期编号与服务/信封错误均给出中文问题，方案不抛异常', () async {
    final card = await seedEditCard(s, '找实习。');
    final p = await propose(card, [
      {'op': 'tense', 'event': 'E9', 'tense': 'ongoing'},
      {'op': 'tense', 'event': 'E1', 'tense': 'future'},
      {'op': 'time', 'event': 'E1', 'date': '2026-02-30', 'precision': 'day'},
    ]);
    expect(p.ops, isEmpty);
    expect(p.problems, hasLength(3));
    final malformed = await proposeCardEdit(
      s,
      FakePlanner(http, {'ops': 'broken', 'reply': 0}),
      card,
      '修改',
    );
    expect(malformed.ops, isEmpty);
    expect(malformed.problems.single, contains('不合规'));
  });

  final realKey = Platform.environment['MODEL_SERVICE_API_KEY'];
  for (var attempt = 1; attempt <= 2; attempt++) {
    for (var scenario = 1; scenario <= 5; scenario++) {
      test(
        'U3真实合同 场景$scenario 第$attempt次',
        () async {
          final text = switch (scenario) {
            1 => '准备开题报告，还要找实习。',
            2 => '找实习。',
            3 => '林晓陪我讨论开题。林晓陪我去医院。',
            4 => '昨天手指划伤。林晓陪着去诊所包扎。',
            _ => '找实习。',
          };
          final card = await seedEditCard(s, text, combine: scenario == 1);
          if (scenario == 5) await ThreadCommands(s).createThread('找工作');
          final instruction = switch (scenario) {
            1 => '开题和找实习是两件事',
            2 => '找实习是正在进行的',
            3 => '林晓只是陪我去医院，和开题没关系',
            4 => '受伤和去医院是一件事',
            _ => '把找实习归到找工作那条线',
          };
          final planner = CardEditPlanner.fromConfig(
            http,
            ModelConfig.defaults,
            key: realKey!,
          );
          final p = await proposeCardEdit(s, planner, card, instruction);
          print(
            '[U3 actual] scenario=$scenario attempt=$attempt ${jsonEncode({
              'ops': [
                for (final op in p.ops) {'op': op.op, 'eventKey': op.eventKey, ...op.fields},
              ],
              'reply': p.reply,
              'problems': p.problems,
              'lines': p.lines,
            })}',
          );
          expect(p.problems, isEmpty);
          expect(p.ops, hasLength(1));
          expect(
            p.ops.single.op,
            {
              1: 'split',
              2: 'tense',
              3: 'mention_remove',
              4: 'merge',
              5: 'link_thread',
            }[scenario],
          );
          if (scenario == 2) expect(p.ops.single.fields['tense'], 'ongoing');
          if (scenario == 3) {
            expect(
              p.ops.single.eventKey,
              (await events(card)).first['event_key'],
            );
          }
          if (scenario == 4) {
            expect(p.reply,contains(RegExp('要|会')));
            expect(p.reply,isNot(contains('已')));
          }
        },
        skip: realKey == null || realKey.trim().isEmpty
            ? '未设置 MODEL_SERVICE_API_KEY'
            : false,
        timeout: const Timeout(Duration(minutes: 3)),
      );
    }
  }
}
