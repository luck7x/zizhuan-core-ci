import 'dart:convert';

import 'package:drift/native.dart';
import 'package:test/test.dart';
import 'package:timezone/data/latest.dart' as tzdata;
import 'package:zizhuan_core/infra/src/ai/envelope.dart';
import 'package:zizhuan_core/legacy/extraction/src/ai/extract_v3_assets.dart';
import 'package:zizhuan_core/legacy/extraction/src/ai/validate_v3.dart';
import 'package:zizhuan_core/legacy/threads/src/commands/threads.dart';
import 'package:zizhuan_core/legacy/extraction/src/corrections/undo.dart';
import 'package:zizhuan_core/people/src/commands/people.dart';
import 'package:zizhuan_core/base/src/clock.dart';
import 'package:zizhuan_core/base/src/ids.dart';
import 'package:zizhuan_core/demo/demo_data.dart';
import 'package:zizhuan_core/demo/demo_seed.dart';
import 'package:zizhuan_core/legacy/threads/src/domain/progress.dart';
import 'package:zizhuan_core/legacy/extraction/src/ai/extractor.dart';
import 'package:zizhuan_core/legacy/extraction/src/pipeline/runner.dart';
import 'package:zizhuan_core/legacy/threads/src/projection/threads.dart' show readThreadProgress;
import 'package:zizhuan_core/assembly/assembly.dart';

class _FallbackExtractor implements ChatExtractor {
  ({String text, String inputIso, List<String> repairErrors})? call;

  @override
  Future<ExtractReply> extract(String text, String inputIso, {List<String> repairErrors = const []}) async {
    call = (text: text, inputIso: inputIso, repairErrors: repairErrors);
    return (error: ProviderErrorKind.network, raw: null);
  }
}

void main() {
  setUpAll(tzdata.initializeTimeZones);

  test('空库加载真实流水线和人工操作，重跑保留纠正，已有卡片时完全不动库', () async {
    final db = assembledDb(NativeDatabase.memory());
    addTearDown(db.close);
    // 输入地是 11 月 13 日；过去约 60 天跨过纽约的夏令时结束日。
    final now = DateTime.utc(2026, 11, 14, 2).millisecondsSinceEpoch;
    final clock = FakeClock(now);
    final s = assembledStore(db, clock, newId: sequentialIds('demo'));
    expect(await seedDemo(s, tzName: 'America/New_York', dayBoundaryMin: 300), 50);
    expect(clock.ms, now, reason: '调用方的时钟不变');

    final cards = await s.q('SELECT * FROM cards ORDER BY input_utc_ms');
    expect(cards, hasLength(50));
    expect(cards.every((card) => card['analysis_state'] == 'done' && card['current_run_id'] != null), isTrue);
    expect(cards.every((card) => card['input_tz'] == 'America/New_York' && card['day_boundary_min'] == 300), isTrue);
    expect(cards.first['input_utc_ms'], DateTime.utc(2026, 9, 14, 16).millisecondsSinceEpoch);
    expect(cards.first['record_date'], '2026-09-14');
    expect(cards.first['input_offset_min'], -240);
    final originalFirst = cards.singleWhere((card) => (card['content'] as String).startsWith('和同学小张'));
    expect(originalFirst['input_utc_ms'], DateTime.utc(2026, 10, 31, 16, 25).millisecondsSinceEpoch);
    expect(originalFirst['record_date'], '2026-10-31');
    expect(originalFirst['input_offset_min'], -240);
    expect(cards.last['input_utc_ms'], DateTime.utc(2026, 11, 13, 22, 30).millisecondsSinceEpoch);
    expect(cards.last['input_offset_min'], -300);
    expect(cards.singleWhere((card) => (card['content'] as String).startsWith('下周四'))['record_date'], '2026-11-13');
    expect(await s.q("SELECT id FROM processing_jobs WHERE kind='analyze_card' AND (state<>'done' OR last_error_class IS NOT NULL OR repair_used<>0)"), isEmpty);
    expect(await s.q("SELECT id FROM analysis_runs WHERE outcome<>'done' OR outcome IS NULL OR finished_utc_ms IS NULL"), isEmpty);
    expect(await s.q('SELECT * FROM analysis_runs'), hasLength(50));
    final outputs = await s.q('SELECT * FROM run_outputs');
    expect(outputs, hasLength(100), reason: '每张卡有真实 extract 和 time 检查点');
    expect(outputs.every((output) => output['dropped_items_json'] == '[]'), isTrue);

    const confirmedNames = demoConfirmedNames;
    final people = await s.q('SELECT * FROM people');
    expect(people, hasLength(13));
    expect(people.map((person) => person['display_name']), unorderedEquals([...confirmedNames,'我']));
    expect(people.every((person) => person['confirmed_utc_ms'] != null), isTrue);
    final aliases = await s.q("SELECT alias FROM person_aliases WHERE scope='global' AND revoked_utc_ms IS NULL");
    expect(aliases.map((alias) => alias['alias']), unorderedEquals(confirmedNames));
    Future<void> expectPending() async {
      final open = await s.q("SELECT * FROM pending_confirmations WHERE state='open' AND kind IN ('new_person','person_choice')");
      expect(open, hasLength(1));
      expect(open.every((pending) => pending['kind'] == 'new_person'), isTrue);
      expect(open.map((pending) => (jsonDecode(pending['payload_json'] as String) as Map)['alias']), unorderedEquals(['王姐']));
    }
    await expectPending();
    expect(await s.q("SELECT * FROM card_people WHERE surface='同事'"), isEmpty);
    expect(await s.q("SELECT * FROM person_aliases WHERE alias='同事'"), isEmpty);
    expect(await s.q('SELECT event_key FROM events'), hasLength(53), reason: '一张双事件卡、一张三事件卡，其余单事件');
    expect(await s.q("SELECT event_key FROM events WHERE tense='planned' AND planned_for_date IS NOT NULL"), hasLength(2));

    final mentionCard = cards.singleWhere((card) => (card['content'] as String).startsWith('食堂又换菜单了'));
    final timeCard = cards.singleWhere((card) => (card['content'] as String).startsWith('昨天晚上和小张'));
    Future<void> expectCorrections() async {
      expect(await s.q('SELECT m.role, m.source FROM card_people m JOIN events e ON e.event_key=m.evidence_key WHERE e.card_id=?', [mentionCard['id']]), [
        {'role': 'mentioned', 'source': 'user'},
      ]);
      expect(await s.q('SELECT occurrence_date, occurs_source, occurs_precision, occurs_start_utc_ms FROM events WHERE card_id=?', [timeCard['id']]), [
        {'occurrence_date': '2026-11-04', 'occurs_source': 'user', 'occurs_precision': 'minute',
          'occurs_start_utc_ms': DateTime.utc(2026, 11, 5, 0).millisecondsSinceEpoch},
      ]);
    }
    await expectCorrections();
    expect(await s.q("SELECT * FROM card_person_overrides WHERE target_kind='mention'"), hasLength(1));
    expect(await s.q("SELECT * FROM user_overrides WHERE target_kind='event_time'"), hasLength(1));
    expect(await s.q('SELECT * FROM command_log'),hasLength(50));
    expect(await readGroups(s),hasLength(1));
    expect(await s.q("SELECT * FROM pending_confirmations WHERE state='open' AND kind='checkin'"), hasLength(1));

    Future<String> dump() async {
      final tables = await s.q("SELECT name FROM sqlite_master WHERE type='table' AND name NOT LIKE 'sqlite_%' AND name NOT GLOB 'search_index*' AND name<>'search_dirty' ORDER BY name");
      return jsonEncode({for (final table in tables) table['name'] as String: await s.q('SELECT * FROM "${table['name']}" ORDER BY rowid')});
    }
    final before = await dump();
    expect(await seedDemo(s, tzName: 'Asia/Tokyo'), 0);
    expect(await dump(), before, reason: '已有卡片时所有表都不变');

    // 试用版“重新识别”仍然使用预置结果，人工纠正继续生效。
    final runner = Runner(s, DemoExtractor(), extractV3Schema);
    for (final card in [mentionCard, timeCard]) {
      await cardCommands(s).reanalyze(card['id'] as String);
      expect(await runner.runNext(), RunResult.done);
    }
    await expectCorrections();
    await expectPending();
  });

  test('凌晨、清晨和晚间加载按逻辑日锚定，所有卡片均不晚于现在', () async {
    final dayZeroTexts = demoCards.where((card) => card.dayOffset == 0).map((card) => card.text).toSet();
    for (final scenario in [
      (hour: 2, expectedDate: '2026-11-16'), // 逻辑今天仍是前一天。
      (hour: 8, expectedDate: '2026-11-17'), // 尚未到点的今天卡片取当前时刻。
      (hour: 23, expectedDate: '2026-11-17'), // 保持逻辑今天。
    ]) {
      final db = assembledDb(NativeDatabase.memory());
      try {
        final now = DateTime.utc(2026, 11, 17, scenario.hour - 8).millisecondsSinceEpoch;
        final s = assembledStore(db, FakeClock(now), newId: sequentialIds('demo'));
        expect(await seedDemo(s, tzName: 'Asia/Shanghai'), 50);
        final cards = await s.q('SELECT content, input_utc_ms, record_date FROM cards ORDER BY input_utc_ms');
        expect(cards, hasLength(50));
        expect(cards.every((card) => (card['input_utc_ms'] as int) <= now && (card['input_utc_ms'] as int) >= now - const Duration(days: 61).inMilliseconds),
            isTrue, reason: '上海 ${scenario.hour}:00 载入，全部卡片在过去约 60 天内');
        final dayZeroCards = cards.where((card) => dayZeroTexts.contains(card['content']));
        expect(dayZeroCards, hasLength(dayZeroTexts.length));
        expect(dayZeroCards.map((card) => card['record_date']), everyElement(scenario.expectedDate));
        expect(cards.last['record_date'], scenario.expectedDate);
      } finally {
        await db.close();
      }
    }
  });

  test('DemoExtractor 的示例结果全部通过 v3 校验，其它原文透传或返回认证错误', () async {
    final fallback = _FallbackExtractor();
    final extractor = DemoExtractor(fallback);
    const inputIso = '2026-11-17T12:00:00+09:00';
    for (final card in demoCards) {
      final reply = await extractor.extract(card.text, inputIso, repairErrors: ['repair']);
      expect(reply.error, isNull);
      final validation = classifyV3(card.text, reply.raw, extractV3Schema);
      expect(validation.fatal, isEmpty, reason: card.text);
      expect(validation.dropped, isEmpty, reason: card.text);
      expect(reply.raw, card.extraction);
      (reply.raw as Map).clear();
      expect((await extractor.extract(card.text, inputIso)).raw, card.extraction);
    }
    expect(fallback.call, isNull, reason: '示例原文不调用真实服务');
    expect(await DemoExtractor().extract('自己新写的日记', inputIso), (error: ProviderErrorKind.auth, raw: null));
    expect(await extractor.extract('自己新写的日记', inputIso, repairErrors: ['missing events']), (error: ProviderErrorKind.network, raw: null));
    expect(fallback.call?.text, '自己新写的日记');
    expect(fallback.call?.inputIso, inputIso);
    expect(fallback.call?.repairErrors, ['missing events']);
  });

  test('50张丰富演示离线载入少于3秒，人物圈子、家人组、建议和多事件归属都可直接展示',() async {
    final db=assembledDb(NativeDatabase.memory());addTearDown(db.close);
    final s=assembledStore(db,FakeClock(DateTime.utc(2026,11,18,12).millisecondsSinceEpoch),newId:sequentialIds('rich-demo'));
    final watch=Stopwatch()..start();expect(await seedDemo(s,tzName:'Asia/Shanghai'),50);watch.stop();
    print('[demo-load] ${watch.elapsedMilliseconds}ms');
    expect(watch.elapsedMilliseconds,lessThan(3000));
    expect(demoCards,hasLength(50));
    final days=<int,int>{};for(final card in demoCards){days[card.dayOffset]=(days[card.dayOffset]??0)+1;}
    expect(demoCards.map((c)=>c.dayOffset).reduce((a,b)=>a<b?a:b),-60);
    expect(days.values,everyElement(inInclusiveRange(1,3)));expect(days[0],3);
    expect(demoCards.where((c)=>c.dayOffset>=-6).length,greaterThanOrEqualTo(8));
    expect(await s.q('SELECT * FROM people WHERE is_self=0'),hasLength(12));
    final effective=await s.q('SELECT * FROM effective_relations');expect(effective,hasLength(16));
    expect(effective.any((r)=>r['basis']=='inferred'),isTrue);expect(effective.any((r)=>r['period']=='past'),isTrue);
    for(final label in ['夫妻','母女','室友','导师','家人']){expect(effective.any((r)=>r['label']==label),isTrue,reason:label);}
    final groups=await readGroups(s);expect(groups.single.name,'家人');expect(groups.single.members,3);
    expect((await s.q('SELECT p.display_name FROM person_group_members m JOIN people p ON p.id=m.person_id WHERE m.group_id=? AND m.revoked_utc_ms IS NULL',[groups.single.id])).map((p)=>p['display_name']),unorderedEquals(['爸爸','妈妈','姐姐']));
    final roommate=(await readGroupSuggestions(s)).single;expect(roommate.name,'室友');
    expect((await s.q('SELECT display_name FROM people WHERE id IN (?,?,?)',roommate.personIds)).map((p)=>p['display_name']),unorderedEquals(['阿杰','大刘','小吴']));
    expect(await s.q('SELECT e.event_key FROM card_people m JOIN events e ON e.event_key=m.evidence_key JOIN cards c ON c.id=e.card_id '
      'WHERE m.person_id IN (?,?,?) AND c.input_utc_ms>=? GROUP BY e.event_key HAVING COUNT(DISTINCT m.person_id)=3',
      [...roommate.personIds,s.now-const Duration(days:14).inMilliseconds]),hasLength(2));
    final fields=await s.q("SELECT p.display_name,f.label,f.value,c.content,f.quote FROM person_field_suggestions f JOIN people p ON p.id=f.person_id JOIN cards c ON c.id=f.card_id WHERE f.state='open'");
    expect(fields,hasLength(2));expect(fields.map((f)=>'${f['display_name']}|${f['label']}|${f['value']}'),unorderedEquals(['小周|专业|计算机','林晓|职业|设计师']));
    expect(fields.every((f)=>(f['content'] as String).contains(f['quote'] as String)),isTrue);
    final hints=await readInstantThreadHints(s);expect(hints.any((h)=>h.title=='开始学吉他'),isTrue);
    final multi=(await s.q("SELECT id FROM cards WHERE content LIKE '现在大三上学期了%'")).single['id'];
    final events=await s.q('SELECT * FROM events WHERE card_id=? ORDER BY ordinal',[multi]);expect(events,hasLength(3));
    expect(events.map((e)=>e['tense']),['ongoing','ongoing','past']);
    expect((await s.q('SELECT e.ordinal,m.surface,m.role FROM card_people m JOIN events e ON e.event_key=m.evidence_key WHERE e.card_id=?',[multi])),[{'ordinal':2,'surface':'大刘','role':'participant'}]);
    expect((await s.q("SELECT e.ordinal,t.title FROM events e JOIN thread_event_links l ON l.event_key=e.event_key JOIN threads t ON t.id=l.thread_id WHERE e.card_id=? AND l.state='linked' ORDER BY e.ordinal",[multi])),[{'ordinal':0,'title':'课题实验'},{'ordinal':1,'title':'找实习'}]);
    expect(await s.q("SELECT event_key FROM events WHERE occurs_status='ambiguous'"),hasLength(1));
    expect(jsonDecode((await s.q("SELECT candidates_json FROM temporal_resolutions WHERE status='ambiguous'")).single['candidates_json'] as String),hasLength(2));
  });

  test('丰富示例走真实流水线，已确认人物的大事与关系均可展示', () async {
    final db = assembledDb(NativeDatabase.memory());
    addTearDown(db.close);
    final now = DateTime.utc(2026, 11, 18, 12).millisecondsSinceEpoch;
    final s = assembledStore(db, FakeClock(now), newId: sequentialIds('facts-demo'));
    expect(await seedDemo(s, tzName: 'Asia/Shanghai'), 50);
    expect(await s.q('SELECT * FROM milestones'), hasLength(4));
    expect(await s.q('SELECT * FROM milestone_people WHERE person_id IS NULL'), isEmpty);
    final relations = await s.q('SELECT * FROM relations');
    expect(relations, hasLength(9));
    expect(relations.any((r) => r['basis'] == 'inferred'), isTrue);
    expect(relations.any((r) => r['period'] == 'past'), isTrue);
    final zhang=(await s.q("SELECT id FROM people WHERE display_name='小张'")).single['id'];
    final directed = relations.singleWhere((r) => r['kind'] == 'teacher_student' && r['b_person_id']==zhang);
    expect(directed['directed'], 1);
    expect((await s.q('SELECT display_name FROM people WHERE id=?', [directed['a_person_id']])).single['display_name'], '陈老师');
    expect((await s.q('SELECT display_name FROM people WHERE id=?', [directed['b_person_id']])).single['display_name'], '小张');
    expect(await s.q("SELECT * FROM temporal_mentions WHERE target='milestone'"), hasLength(3));
    final cards = await s.q('SELECT input_utc_ms FROM cards');
    expect(cards.every((c) => (c['input_utc_ms'] as int) <= now && (c['input_utc_ms'] as int) >= now - const Duration(days: 61).inMilliseconds), isTrue);
  });

  test('示例四条事件线有两条进行中、没有下文和已结束，含顺带一提、关键节点及唯一 check-in', () async {
    final db = assembledDb(NativeDatabase.memory());
    addTearDown(db.close);
    final s = assembledStore(db, FakeClock(DateTime.utc(2026, 11, 18, 12).millisecondsSinceEpoch), newId: sequentialIds('threads-demo'));
    expect(await seedDemo(s, tzName: 'Asia/Shanghai'), 50);
    final threads = await s.q('SELECT * FROM threads');
    expect({for (final t in threads) t['title']: t['status']}, {'课题实验': 'active', '找实习':'active','找房子': 'no_followup', '雅思': 'ended'});
    final experiment = threads.singleWhere((t) => t['title'] == '课题实验');
    final links = await s.q('SELECT * FROM thread_event_links WHERE thread_id=?', [experiment['id']]);
    expect(links.where((l) => l['kind_effective'] == 'progress'), hasLength(4));
    expect(links.where((l) => l['kind_effective'] == 'mention'), hasLength(1));
    expect(links.where((l) => l['is_key'] == 1), hasLength(1));
    final housing = threads.singleWhere((t) => t['title'] == '找房子');
    final progress = cardProgress(await readThreadProgress(s, housing['id'] as String));
    expect(progress, hasLength(3));
    expect(progressIntervals(progress), everyElement(allOf(greaterThanOrEqualTo(3), lessThanOrEqualTo(5))));
    expect(medianInterval(progress), 3.5);
    expect(staleAfterDays(progress), 14);
    final age = (s.now - progress.last.utcMs) / const Duration(days: 1).inMilliseconds;
    expect(age, greaterThan(3 * medianInterval(progress)!));
    expect(age, greaterThan(staleAfterDays(progress)));
    expect(progress.every((p) => p.utcMs >= s.now - const Duration(days: 61).inMilliseconds &&
        p.utcMs <= s.now - const Duration(days: 16).inMilliseconds), isTrue);
    final driving = threads.singleWhere((t) => t['title'] == '雅思');
    final drivingProgress = cardProgress(await readThreadProgress(s, driving['id'] as String));
    expect(drivingProgress, hasLength(3));
    expect(drivingProgress.every((p) => p.utcMs >= s.now - const Duration(days: 56).inMilliseconds &&
        p.utcMs <= s.now - const Duration(days: 41).inMilliseconds), isTrue);
    expect(driving['started_utc_ms'], drivingProgress.first.utcMs);
    final drivingHistory = await s.q('SELECT * FROM thread_status_history WHERE thread_id=? ORDER BY effective_utc_ms, recorded_utc_ms, rowid', [driving['id']]);
    expect(drivingHistory.first, allOf(containsPair('reason', 'start'), containsPair('effective_utc_ms', drivingProgress.first.utcMs)));
    expect(drivingHistory.last, allOf(containsPair('status', 'ended'), containsPair('source', 'user'),
        containsPair('effective_utc_ms', drivingProgress.last.utcMs + const Duration(days: 1).inMilliseconds)));
    expect(s.now - (drivingHistory.last['effective_utc_ms'] as int), greaterThanOrEqualTo(const Duration(days: 10).inMilliseconds));
    final pending = await s.q("SELECT * FROM pending_confirmations WHERE kind='checkin' AND state='open'");
    expect(pending, hasLength(1));
    expect(pending.single['thread_id'], housing['id']);
    expect(jsonDecode(pending.single['payload_json'] as String), allOf(containsPair('progress_count', 3), containsPair('median_interval_days', 3.5)));
    final history = await s.q('SELECT * FROM thread_status_history ORDER BY rowid');
    await evaluateThreads(s);
    expect(await s.q("SELECT * FROM pending_confirmations WHERE kind='checkin' AND state='open'"), pending);
    expect(await s.q('SELECT * FROM thread_status_history ORDER BY rowid'), history);
  });

  test('示例预置三卡跨两日的离线健身建议，建/不用都能点击并一次撤销',() async {
    final db=assembledDb(NativeDatabase.memory());addTearDown(db.close);
    final s=assembledStore(db,FakeClock(DateTime.utc(2026,11,18,12).millisecondsSinceEpoch),newId:sequentialIds('suggest-demo'));
    expect(await seedDemo(s,tzName:'Asia/Shanghai'),50);
    final suggestion=(await readOpenSuggestion(s))!;
    expect(suggestion.title,'健身');expect(suggestion.cards,3);expect(suggestion.days,2);
    expect(await s.q("SELECT name FROM sqlite_master WHERE name='embeddings'"),isEmpty);
    final reject=await ThreadCommands(s).rejectSuggestion(suggestion.id);
    expect(await readOpenSuggestion(s),isNull);
    await UndoCommands(s).undo(reject);
    final reopened=(await readOpenSuggestion(s))!;
    expect([reopened.id,reopened.title,reopened.cards,reopened.days,reopened.dates],
      [suggestion.id,suggestion.title,suggestion.cards,suggestion.days,suggestion.dates]);
    final accepted=await ThreadCommands(s).acceptSuggestion(suggestion.id);
    expect(await readOpenSuggestion(s),isNull);
    final thread=(await s.q("SELECT * FROM threads WHERE title='健身'")).single;
    expect(await s.q("SELECT * FROM thread_event_links WHERE thread_id=? AND state='linked' AND via='manual'",[thread['id']]),hasLength(3));
    await UndoCommands(s).undo(accepted);
    final restored=(await readOpenSuggestion(s))!;
    expect([restored.id,restored.title,restored.cards,restored.days,restored.dates],
      [suggestion.id,suggestion.title,suggestion.cards,suggestion.days,suggestion.dates]);
    expect((await s.q('SELECT archived_utc_ms FROM threads WHERE id=?',[thread['id']])).single['archived_utc_ms'],isNotNull);
  });
}
