import 'dart:convert';

import 'package:drift/native.dart';
import 'package:test/test.dart';
import 'package:timezone/data/latest.dart' as tzdata;
import 'package:zizhuan_core/legacy/extraction/src/ai/extract_v3_assets.dart';
import 'package:zizhuan_core/cards/src/cards.dart';
import 'package:zizhuan_core/legacy/extraction/src/corrections/corrections.dart';
import 'package:zizhuan_core/legacy/threads/src/commands/threads.dart';
import 'package:zizhuan_core/legacy/extraction/src/corrections/undo.dart';
import 'package:zizhuan_core/base/src/clock.dart';
import 'package:zizhuan_core/base/src/ids.dart';
import 'package:zizhuan_core/infra/src/db/database.dart';
import 'package:zizhuan_core/legacy/extraction/src/pipeline/runner.dart';
import 'package:zizhuan_core/infra/src/db/store.dart';
import 'package:zizhuan_core/legacy/extraction/src/projection/rebuild.dart';

import '../pipeline_test.dart' show FakeExtractor, fakeV3;
import 'package:zizhuan_core/infra/src/commands/command_log.dart';
import 'package:zizhuan_core/assembly/assembly.dart';

void main() {
  setUpAll(tzdata.initializeTimeZones);
  late AppDb db;
  late Store s;
  late CardCommands cards;
  late CorrectionCommands corrections;
  late ThreadCommands threads;
  late UndoCommands undo;
  late FakeExtractor fx;
  late Runner runner;
  setUp(() {
    db = assembledDb(NativeDatabase.memory());
    s = assembledStore(
      db,
      FakeClock(DateTime.utc(2026, 11, 19, 12).millisecondsSinceEpoch),
      newId: sequentialIds('segment'),
    );
    cards = cardCommands(s);
    corrections = CorrectionCommands(s);
    threads = ThreadCommands(s);
    undo = UndoCommands(s);
    fx = FakeExtractor();
    runner = Runner(s, fx, extractV3Schema);
  });
  tearDown(() => db.close());

  Map one(String text) {
    final raw = fakeV3(text);
    raw['segments'] = [
      {'text': text},
    ];
    raw['events'] = [
      {
        'segment': 0,
        'summary': '准备开题和找实习',
        'tense': 'ongoing',
        'self_project_hint': 'possible',
        'mentions': [],
        'time_mentions': [
          if (text.contains('昨天'))
            {
              'surface': '昨天',
              'occurrence': 1,
              'role': 'when',
              'target': 'event',
            },
        ],
      },
    ];
    return raw;
  }

  Future<String> publish(
    String text, {
    Map Function(String)? extraction,
  }) async {
    final card = await cards.writeCard(text);
    fx.script.add(
      (content) => (error: null, raw: (extraction ?? one)(content)),
    );
    expect(await runner.runNext(), RunResult.done);
    return card;
  }

  Future<List<Row>> events(String card) =>
      s.q('SELECT * FROM events WHERE card_id=? ORDER BY ordinal', [card]);
  Future<String> run(String card) async =>
      (await events(card)).first['source_run_id'] as String;
  Future<String> key(String card) async =>
      (await events(card)).first['event_key'] as String;
  Future<List<Row>> links() => s.q(
    "SELECT event_key,thread_id,via FROM thread_event_links WHERE state='linked' ORDER BY event_key",
  );
  Future<List<Row>> states(String command) => s.q(
    'SELECT target_kind,remap_state FROM user_overrides WHERE origin_command_id=? ORDER BY rowid',
    [command],
  );
  Future<void> rerun(
    String card,
    Map Function(String) extraction, {
    bool enqueue = true,
  }) async {
    if (enqueue) await cards.reanalyze(card);
    fx.script.add((content) => (error: null, raw: extraction(content)));
    expect(await runner.runNext(), RunResult.done);
  }

  test('逗号后拆分按位置分配人物和时间，左半独占原链接，新key和检查点稳定，右半可继续纠正人物', () async {
    const text = '昨天陆青陪我准备开题，今天乔宁和我找实习。';
    Map extraction(String content) {
      final raw = one(content);
      raw['people'] = [
        for (var i = 0; i < 2; i++)
          {
            'ref': 'p$i',
            'surface': ['陆青', '乔宁'][i],
            'descriptor': '',
          },
      ];
      ((raw['events'] as List).single as Map)['mentions'] = [
        for (var i = 0; i < 2; i++) {'person': 'p$i', 'role': 'participant'},
      ];
      (((raw['events'] as List).single as Map)['time_mentions'] as List).add(
        {'surface': '今天', 'occurrence': 1, 'role': 'when', 'target': 'event'},
      );
      return raw;
    }

    final card = await publish(text, extraction: extraction),
        original = await key(card),
        thread = await threads.createThread('课题');
    await threads.linkThread(original, thread);
    final checkpoints = await s.q(
      'SELECT * FROM run_outputs WHERE run_id=? ORDER BY stage',
      [await run(card)],
    );
    final command = await corrections.splitEvent(
      card,
      original,
      text.indexOf('今天'),
      expectedRevision: 1,
      expectedRunId: await run(card),
    );
    final result = await events(card),
        right = result.last['event_key'] as String;
    expect(result.map((e) => e['event_key']), [original, right]);
    expect(right, isNot(original));
    expect(result.map((e) => [e['span_start'], e['span_end']]), [
      [0, text.indexOf('今天')],
      [text.indexOf('今天'), text.length],
    ]);
    expect(
      (await s.q(
        'SELECT e.ordinal,m.surface FROM card_people m JOIN events e ON e.event_key=m.evidence_key ORDER BY e.ordinal',
      )).map((r) => [r['ordinal'], r['surface']]),
      [
        [0, '陆青'],
        [1, '乔宁'],
      ],
    );
    expect(result.map((e) => e['occurrence_date']), [
      '2026-11-18',
      '2026-11-19',
    ]);
    expect(await links(), [
      {'event_key': original, 'thread_id': thread, 'via': 'manual'},
    ]);
    expect(
      await s.q('SELECT event_key,span_start FROM temporal_mentions ORDER BY span_start'),
      [{'event_key': original, 'span_start': 0}, {'event_key': right, 'span_start': text.indexOf('今天')}],
    );
    await rebuildProjection(s, card);
    await rebuildProjection(s, card);
    expect((await events(card)).map((e) => e['event_key']), [original, right]);
    expect(
      await s.q('SELECT * FROM run_outputs WHERE run_id=? ORDER BY stage', [
        await run(card),
      ]),
      checkpoints,
    );
    final value = jsonDecode(
      (await s.q(
            'SELECT value_json FROM user_overrides WHERE origin_command_id=?',
            [command],
          )).single['value_json']
          as String,
    ) as Map;
    expect(value['boundaries'], hasLength(2));
    final changed = await personCorrections(s).overrideMention(
      card,
      [(eventKey: right, selector: 'alias:乔宁')],
      role: 'mentioned',
      expectedRevision: 1,
      expectedRunId: await run(card),
    );
    expect(
      (await s.q('SELECT role FROM card_people WHERE evidence_key=?', [
        right,
      ])).single['role'],
      'mentioned',
    );
    await undo.undo(changed);
    expect(
      (await s.q('SELECT role FROM card_people WHERE evidence_key=?', [
        right,
      ])).single['role'],
      'participant',
    );
  });

  test('拆分再改右半摘要，新run保持段与摘要；依次撤销恢复原身份、覆盖、链接，即使模型已改变切分', () async {
    const text = '昨天准备开题，找实习。';
    final card = await publish(text),
        original = await key(card),
        thread = await threads.createThread('课题');
    final linked = await threads.linkThread(original, thread),
        before = (await events(card)).single;
    final split = await corrections.splitEvent(
      card,
      original,
      text.indexOf('找实习'),
    );
    final right = (await events(card)).last['event_key'] as String;
    final summary = await corrections.overrideSummary(card, right, '求职准备');
    Map newExtraction(String content) {
      final raw = one(content), at = content.indexOf('找实习');
      raw['segments'] = [
        {'text': content.substring(0, at)},
        {'text': content.substring(at)},
      ];
      final base = (raw['events'] as List).single as Map;
      raw['events'] = [
        {...base, 'summary': '开题准备'},
        {...base, 'segment': 1, 'summary': '找实习', 'time_mentions': []},
      ];
      return raw;
    }

    await rerun(card, newExtraction);
    final result = await events(card);
    expect(result.map((e) => e['event_key']), [original, right]);
    expect(result.last['summary'], '求职准备');
    expect(result.last['occurrence_date'], '2026-11-18');
    expect((await states(summary)).single['remap_state'], 'ok');
    await expectLater(
      undo.undo(split),
      throwsA(
        isA<CommandRejected>().having(
          (e) => e.reason,
          'reason',
          'later_changes',
        ),
      ),
    );
    await undo.undo(summary);
    expect((await events(card)).last['summary'], '找实习');
    await undo.undo(split);
    final restored = (await events(card)).single;
    expect(
      [restored['event_key'], restored['span_start'], restored['span_end']],
      [original, before['span_start'], before['span_end']],
    );
    expect(
      (await s.q('SELECT state FROM event_identities WHERE event_key=?', [
        right,
      ])).single['state'],
      'retired',
    );
    expect((await states(linked)).single['remap_state'], 'ok');
    expect(await links(), [
      {'event_key': original, 'thread_id': thread, 'via': 'manual'},
    ]);
  });

  test('合并只保留前一key，后一件整事件覆盖待复核并移除链接；撤销复活身份、恢复覆盖状态与链接', () async {
    final card = await publish(
      '昨天开题。今天找实习。',
      extraction: (text) => fakeV3(text, times: {0: '昨天', 1: '今天'}),
    );
    final before = await events(card),
        left = before.first['event_key'] as String,
        right = before.last['event_key'] as String,
        source = await run(card);
    final thread = await threads.createThread('找实习');
    final time = await corrections.overrideEventTime(
      card,
      right,
      (date: '2026-11-21', precision: 'day', startMin: null, endMin: null),
      expectedRevision: 1,
      expectedRunId: source,
    );
    final tense = await corrections.overrideTense(
      card,
      right,
      'planned',
      expectedRevision: 1,
      expectedRunId: source,
    );
    final summary = await corrections.overrideSummary(card, right, '秋招准备');
    final link = await threads.linkThread(right, thread),
        expected = (await events(card)).last;
    final merge = await corrections.mergeWithNext(card, left);
    expect((await events(card)).single['event_key'], left);
    expect(
      (await s.q('SELECT state FROM event_identities WHERE event_key=?', [
        right,
      ])).single['state'],
      'retired',
    );
    for (final command in [time, tense, summary, link]) {
      expect((await states(command)).single['remap_state'], 'needs_review');
    }
    expect(await links(), isEmpty);
    await undo.undo(merge);
    expect((await events(card)).last, expected);
    expect(
      (await s.q('SELECT state FROM event_identities WHERE event_key=?', [
        right,
      ])).single['state'],
      'active',
    );
    for (final command in [time, tense, summary, link]) {
      expect((await states(command)).single['remap_state'], 'ok');
    }
    expect((await links()).single['event_key'], right);
  });

  test('拆分拒绝非标点/区间外边界，末事件无法合并；空摘要及过期版本拒绝且没有部分写入', () async {
    const text = '昨天准备开题，找实习。';
    final card = await publish(text), event = await key(card);
    Future<String> dump() async => jsonEncode([
      await s.q('SELECT * FROM event_identities'),
      await s.q('SELECT * FROM user_overrides'),
      await s.q('SELECT * FROM command_log'),
      await events(card),
    ]);
    final before = await dump();
    for (final at in [0, text.length, text.indexOf('开题') + 1]) {
      await expectLater(
        corrections.splitEvent(card, event, at),
        throwsA(
          isA<CommandRejected>().having(
            (e) => e.reason,
            'reason',
            'bad_boundary',
          ),
        ),
      );
    }
    await expectLater(
      corrections.mergeWithNext(card, event),
      throwsA(
        isA<CommandRejected>().having((e) => e.reason, 'reason', 'no_next'),
      ),
    );
    await expectLater(
      corrections.overrideSummary(card, event, '  '),
      throwsA(
        isA<CommandRejected>().having((e) => e.reason, 'reason', 'empty'),
      ),
    );
    await expectLater(
      corrections.splitEvent(
        card,
        event,
        text.indexOf('找实习'),
        expectedRevision: 2,
      ),
      throwsA(
        isA<CommandRejected>().having((e) => e.reason, 'reason', 'stale'),
      ),
    );
    await expectLater(
      corrections.overrideSummary(card, event, '摘要', expectedRunId: 'old'),
      throwsA(
        isA<CommandRejected>().having((e) => e.reason, 'reason', 'stale'),
      ),
    );
    expect(await dump(), before);
  });

  test('编辑原文使整条人工分段needs_review，新run回到模型切分', () async {
    const text = '昨天准备开题，找实习。';
    final card = await publish(text), event = await key(card);
    final split = await corrections.splitEvent(
      card,
      event,
      text.indexOf('找实习'),
    );
    await cards.editCard(card, '昨天认真准备开题，找实习。', expectedRevision: 1);
    expect((await states(split)).single['remap_state'], 'needs_review');
    await rerun(card, one, enqueue: false);
    expect(await events(card), hasLength(1));
    expect((await states(split)).single['remap_state'], 'needs_review');
  });

  test('resetEvent撤回摘要且可撤销；resetSegmentation回到模型分段，撤销恢复右半身份和摘要', () async {
    const text = '昨天准备开题，找实习。';
    final card = await publish(text), original = await key(card);
    await corrections.splitEvent(card, original, text.indexOf('找实习'));
    final right = (await events(card)).last['event_key'] as String;
    await corrections.overrideSummary(card, right, '秋招准备');
    final reset = await corrections.resetEvent(
      card,
      right,
      expectedRevision: 1,
      expectedRunId: await run(card),
    );
    expect((await events(card)).last['summary'], '找实习');
    final segmentationReset = await corrections.resetSegmentation(
      card,
      expectedRevision: 1,
      expectedRunId: await run(card),
    );
    expect(await events(card), hasLength(1));
    await undo.undo(segmentationReset);
    expect((await events(card)).last['event_key'], right);
    await undo.undo(reset);
    expect((await events(card)).last['summary'], '秋招准备');
  });

  test('事实在两段间无法唯一定位时，相关覆盖待复核，撤销恢复原状态', () async {
    const text = '乔宁讨论开题，乔宁谈到毕业。';
    Map extraction(String content) {
      final raw = one(content);
      raw['people'] = [{'ref': 'p1', 'surface': '乔宁', 'descriptor': ''}];
      ((raw['events'] as List).single as Map)['mentions'] = [{'person': 'p1', 'role': 'mentioned'}];
      raw['milestones'] = [{'ref': 'm1', 'persons': ['p1'], 'title': '学业进展', 'segment': 0}];
      return raw;
    }
    final card = await publish(text, extraction: extraction), original = await key(card);
    final fact = (await s.q('SELECT fact_key FROM milestones')).single['fact_key'] as String;
    final deleted = await corrections.deleteMilestone(fact);
    final split = await corrections.splitEvent(card, original, text.lastIndexOf('乔宁'));
    expect((await states(deleted)).single['remap_state'], 'needs_review');
    expect(await s.q('SELECT * FROM milestones'), isEmpty);
    await undo.undo(split);
    expect((await states(deleted)).single['remap_state'], 'ok');
    expect((await s.q('SELECT state FROM fact_identities WHERE fact_key=?', [fact])).single['state'], 'active');
    expect(await s.q('SELECT * FROM milestones'), isEmpty, reason: '原来的删除与拒绝仍然成立');
  });

  test('大事和关系也按有效段定位，指向大事的时间不串到左半，检查点不改写', () async {
    const text = '昨天写开题，乔宁和许岚是同学，乔宁下周二答辩。';
    for (final person in ['乔宁', '许岚']) {
      await s.x(
        'INSERT INTO people(id,display_name,palette_id,confirmed_utc_ms) VALUES (?,?,0,?)',
        [person, person, s.now],
      );
      await s.x(
        "INSERT INTO person_aliases(id,person_id,alias,alias_norm,source,scope,created_utc_ms) VALUES (?,?,?,?,'user','global',?)",
        [s.newId(), person, person, person, s.now],
      );
    }
    Map extraction(String content) {
      final raw = one(content);
      raw['people'] = [
        {'ref': 'p1', 'surface': '乔宁', 'descriptor': ''},
        {'ref': 'p2', 'surface': '许岚', 'descriptor': ''},
      ];
      final event = (raw['events'] as List).single as Map;
      event['mentions'] = [
        {'person': 'p1', 'role': 'mentioned'},
        {'person': 'p2', 'role': 'mentioned'},
      ];
      (event['time_mentions'] as List).add({
        'surface': '下周二',
        'occurrence': 1,
        'role': 'when',
        'target': 'm1',
      });
      raw['milestones'] = [
        {
          'ref': 'm1',
          'persons': ['p1'],
          'title': '答辩',
          'segment': 0,
        },
      ];
      raw['relations'] = [
        {
          'a': 'p1',
          'b': 'p2',
          'kind': 'classmate',
          'period': 'current',
          'basis': 'explicit',
          'segment': 0,
        },
      ];
      return raw;
    }

    final card = await publish(text, extraction: extraction),
        original = await key(card);
    await corrections.splitEvent(card, original, text.indexOf('乔宁'));
    final right = (await events(card)).last['event_key'];
    expect(
      (await s.q('SELECT source_event_key FROM milestones'))
          .single['source_event_key'],
      right,
    );
    expect(
      (await s.q('SELECT source_event_key FROM relations'))
          .single['source_event_key'],
      right,
    );
    expect(
      (await s.q(
        "SELECT event_key,span_start FROM temporal_mentions WHERE target='milestone'",
      )).single,
      {'event_key': right, 'span_start': text.indexOf('下周二')},
    );
  });
}
