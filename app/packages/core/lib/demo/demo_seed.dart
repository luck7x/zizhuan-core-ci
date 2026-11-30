import 'dart:convert';

import 'package:timezone/timezone.dart' as tz;

import '../infra/src/ai/envelope.dart';
import '../legacy/extraction/src/ai/extract_v3_assets.dart';
import '../legacy/extraction/src/corrections/corrections.dart';
import '../people/src/commands/people.dart';
import '../legacy/threads/src/commands/threads.dart';
import '../infra/src/commands/command_log.dart';
import '../base/src/clock.dart';
import '../base/src/logical_day.dart' show logicalDate, utcMsToWall;
import '../legacy/threads/src/domain/suggestions.dart';
import '../legacy/extraction/src/ai/extractor.dart';
import '../legacy/extraction/src/pipeline/runner.dart';
import '../infra/src/db/store.dart';
import '../people/src/pipeline/group_suggestions.dart';
import '../people/src/pipeline/person_info_context.dart';
import 'demo_data.dart';
import '../assembly/assembly.dart';

class _DemoGroupName implements GroupNamePlanner {
  @override
  Future<String?> name(List<String> summaries, List<String> titles) async =>
      '室友';
}

/// 其他两人的关系标签尚无专用界面命令，使用公开 CommandJournal 保留来源与通用撤销能力。
Future<void> _demoRelationLabel(
  Store s,
  String first,
  String second,
  String kind,
  String label,
) async {
  final pair = [first, second]..sort();
  final fact = (await s.q(
    "SELECT fact_key FROM relations WHERE a_person_id=? AND b_person_id=? AND kind=? AND period='current'",
    [pair[0], pair[1], kind],
  )).single;
  final journal = CommandJournal(s),
      command = await CommandJournal(s)
          .record('demoRelationLabel', args: {'factKey': fact['fact_key']});
  await journal.insertOwned('user_relations', command, {
    'relation_key': s.newId(),
    'a_person_id': pair[0],
    'b_person_id': pair[1],
    'kind': kind,
    'directed': 0,
    'period': 'current',
    'label': label,
    'replaces_fact_key': fact['fact_key'],
    'state': 'active',
    'created_utc_ms': s.now,
  });
}

/// 示例原文固定使用预置结果；其它原文交给 fallback，无 fallback 等同没有密钥。
class DemoExtractor implements ChatExtractor {
  DemoExtractor([this.fallback]);
  final ChatExtractor? fallback;

  @override
  Future<ExtractReply> extract(
    String text,
    String inputIso, {
    List<String> repairErrors = const [],
  }) async {
    for (final card in demoCards) {
      if (card.text == text) {
        // 每次返回独立 JSON，避免调用方修改结果后影响示例卡片的重新识别。
        return (error: null, raw: jsonDecode(jsonEncode(card.extraction)));
      }
    }
    final next = fallback;
    return next == null
        ? (error: ProviderErrorKind.auth, raw: null)
        : next.extract(text, inputIso, repairErrors: repairErrors);
  }
}

/// 空库才加载；按输入地逻辑日锚定，当天尚未到点的卡片取当前时刻，保持今天有三张且不在未来。
/// 原文、识别、确认、纠正均走现有命令。
/// 调用方先初始化 timezone 数据，并在启动常规 Runner 前等待加载完成。
Future<int> seedDemo(
  Store s, {
  required String tzName,
  int dayBoundaryMin = 240,
}) => s.tx(() async {
  if ((await s.q('SELECT 1 FROM cards LIMIT 1')).isNotEmpty) return 0;

  final now = s.now;
  final location = tz.getLocation(tzName);
  final anchorDate = logicalDate(utcMsToWall(tzName, now), dayBoundaryMin);
  int inputTime(DemoCard card) {
    final hm = card.time.split(':').map(int.parse).toList();
    final at = tz.TZDateTime(
      location,
      anchorDate.year,
      anchorDate.month,
      anchorDate.day + card.dayOffset,
      hm[0],
      hm[1],
    ).millisecondsSinceEpoch;
    return card.dayOffset == 0 && at > now ? now : at;
  }

  final clock = FakeClock(now);
  // 共享数据库和 ID 生成器，只替换此加载过程的时钟，不修改调用方的时钟。
  final demo = assembledStore(s.db, clock, newId: s.newId);
  final cards = cardCommands(demo);
  final ids = <String>[];
  for (final card in demoCards) {
    clock.ms = inputTime(card);
    ids.add(
      await cards.writeCard(
        card.text,
        tzName: tzName,
        dayBoundaryMin: dayBoundaryMin,
      ),
    );
  }

  clock.ms = now;
  final runner = Runner(demo, DemoExtractor(), extractV3Schema);
  final people = peopleCommands(demo), confirmed = <String>{};
  var completed = 0;
  while (true) {
    final result = await runner.runNext();
    if (result == null) break;
    if (result != RunResult.done) throw StateError('示例识别未完成：$result');
    completed++;
    // 边识别边确认，后面的卡直接消费已有别名，避免最后反复重建整批卡片。
    for (final pending in await demo.q(
      "SELECT * FROM pending_confirmations WHERE state='open' AND kind IN ('new_person','person_choice') ORDER BY rowid",
    )) {
      final name =
          (jsonDecode(pending['payload_json'] as String) as Map)['alias']
              as String;
      if (!demoConfirmedNames.contains(name) || !confirmed.add(name)) continue;
      await people.confirmPerson(
        pending['id'] as String,
        NewPerson(name: name, remember: true),
        generation: pending['generation'] as int,
      );
    }
  }
  if (completed != demoCards.length) throw StateError('示例识别任务未全部完成');

  if (confirmed.length != demoConfirmedNames.length) {
    throw StateError('演示人物未全部确认');
  }
  final personIds = {
    for (final p in await demo.q(
      'SELECT id,display_name FROM people WHERE is_self=0',
    ))
      p['display_name'] as String: p['id'] as String,
  };
  await people.createGroup(
    '家人',
    personIds: [
      for (final name in ['爸爸', '妈妈', '姐姐']) personIds[name]!,
    ],
  );
  await people.addPersonField(personIds['姐姐']!, '生日', value: '3月8日');
  await people.addPersonField(personIds['陈老师']!, '关系', value: '导师');
  await people.addPersonField(personIds['爸爸']!, '爱好', value: '修收音机');
  await people.editPerson(
    personIds['陈老师']!,
    relationToMe: (kind: 'teacher_student', personIsA: true, label: '导师'),
  );
  for (final name in ['阿杰', '大刘', '小吴']) {
    await people.editPerson(
      personIds[name]!,
      relationToMe: (kind: 'friend', personIsA: false, label: '室友'),
    );
  }
  for (final name in ['爸爸', '妈妈', '姐姐']) {
    await people.editPerson(
      personIds[name]!,
      relationToMe: (kind: 'family', personIsA: false, label: '家人'),
    );
  }

  // 食堂这张卡把小张从 AI 误判的“一起”改为“只是提到”。
  final mentionIndex = demoCards.indexWhere(
    (card) => card.text.startsWith('食堂又换菜单了'),
  );
  final mentionCard = (await demo.q('SELECT * FROM cards WHERE id=?', [
    ids[mentionIndex],
  ])).single;
  final mention = (await demo.q(
    'SELECT e.event_key, m.selectors FROM events e JOIN card_people m ON m.evidence_key=e.event_key WHERE e.card_id=?',
    [mentionCard['id']],
  )).single;
  final corrections = CorrectionCommands(demo);
  await personCorrections(demo).overrideMention(
    mentionCard['id'] as String,
    [
      for (final selector in (jsonDecode(
        mention['selectors'] as String,
      ) as List).cast<String>())
        (eventKey: mention['event_key'] as String, selector: selector),
    ],
    role: 'mentioned',
    expectedRevision: mentionCard['revision'] as int,
    expectedRunId: mentionCard['current_run_id'] as String,
  );

  // 把螺蛳粉这件事从“昨天晚上”细化到输入日前一天的 19:00。
  final timeIndex = demoCards.indexWhere(
    (card) => card.text.startsWith('昨天晚上和小张'),
  );
  final timeCard = (await demo.q('SELECT * FROM cards WHERE id=?', [
    ids[timeIndex],
  ])).single;
  final event = (await demo.q(
    'SELECT event_key, occurrence_date FROM events WHERE card_id=?',
    [timeCard['id']],
  )).single;
  await corrections.overrideEventTime(
    timeCard['id'] as String,
    event['event_key'] as String,
    (
      date: event['occurrence_date'] as String,
      precision: 'minute',
      startMin: 19 * 60,
      endMin: null,
    ),
    expectedRevision: timeCard['revision'] as int,
    expectedRunId: timeCard['current_run_id'] as String,
  );
  final threads = ThreadCommands(demo);
  for (final thread in demoThreads) {
    final linked = [
      for (final link in thread.links)
        (
          link: link,
          index: demoCards.indexWhere(
            (card) => card.text.startsWith(link.cardPrefix),
          ),
        ),
    ];
    linked.sort(
      (a, b) =>
          inputTime(demoCards[a.index])
              .compareTo(inputTime(demoCards[b.index])),
    );
    clock.ms = thread.ended
        ? inputTime(demoCards[linked.first.index])
        : tz.TZDateTime(
            location,
            anchorDate.year,
            anchorDate.month,
            anchorDate.day + thread.createdDayOffset,
            8,
          ).millisecondsSinceEpoch;
    final id = await threads.createThread(thread.name, aliases: [thread.name]);
    // 按实际记录顺序归入；不能先在“现在”制造 stale，再倒拨时钟写结束历史。
    for (final item in linked) {
      clock.ms = inputTime(demoCards[item.index]);
      final event = (await demo.q(
        'SELECT event_key FROM events WHERE card_id=? AND ordinal=?',
        [ids[item.index], item.link.ordinal],
      )).single;
      await threads.linkThread(
        event['event_key'] as String,
        id,
        kind: item.link.kind,
      );
      if (item.link.isKey) {
        await threads.markKey(event['event_key'] as String, id, true);
      }
    }
    if (thread.ended) {
      final last = utcMsToWall(tzName, inputTime(demoCards[linked.last.index]));
      final end = tz.TZDateTime(
        location,
        last.year,
        last.month,
        last.day + 1,
        last.hour,
        last.minute,
      ).millisecondsSinceEpoch;
      clock.ms = end > now ? now : end;
      await threads.setThreadStatus(id, 'ended');
    }
  }
  clock.ms = now;
  await evaluateThreads(demo, tzName: tzName);
  await _demoRelationLabel(
    demo,
    personIds['爸爸']!,
    personIds['妈妈']!,
    'partner',
    '夫妻',
  );
  await _demoRelationLabel(
    demo,
    personIds['妈妈']!,
    personIds['姐姐']!,
    'family',
    '母女',
  );
  await _demoRelationLabel(
    demo,
    personIds['阿杰']!,
    personIds['大刘']!,
    'friend',
    '室友',
  );
  // 离线试用版直接预置健身建议；接受 / 拒绝仍走公开命令。
  final memberCards = <String>[], memberEvents = <String>[];
  for (var i = 0; i < demoCards.length; i++) {
    if (!demoCards[i].text.startsWith('健身')) continue;
    memberCards.add(ids[i]);
    memberEvents.addAll(
      (await demo.q(
        'SELECT event_key FROM events WHERE card_id=? ORDER BY ordinal',
        [ids[i]],
      )).map((e) => e['event_key'] as String),
    );
  }
  await demo.x(
    "INSERT INTO thread_suggestions(id,signature,title,member_event_keys_json,member_card_ids_json,state,created_utc_ms) VALUES (?,?,?,?,?,'open',?)",
    [
      demo.newId(),
      suggestionSignature(memberCards),
      '健身',
      jsonEncode(memberEvents),
      jsonEncode(memberCards..sort()),
      now,
    ],
  );
  await enqueueGroupSuggestions(
    demo,
    planner: _DemoGroupName(),
    tzName: tzName,
  );
  for (final item in [
    (person: '小周', label: '专业', value: '计算机', prefix: '同门小周说自己的专业'),
    (person: '林晓', label: '职业', value: '设计师', prefix: '林晓说自己的职业'),
  ]) {
    final index = demoCards.indexWhere(
      (card) => card.text.startsWith(item.prefix),
    );
    final context = (await readPersonInfoContext(
      demo,
      personIds[item.person]!,
    ))!;
    await publishPersonInfoSuggestions(demo, context, [
      {
        'label': item.label,
        'value': item.value,
        'card_id': ids[index],
        'quote': demoCards[index].text,
      },
    ]);
  }
  return demoCards.length;
});
