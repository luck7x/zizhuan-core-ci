import 'dart:convert';

import 'package:drift/native.dart';
import 'package:test/test.dart';
import 'package:timezone/data/latest.dart' as tzdata;
import 'package:zizhuan_core/legacy/extraction/src/ai/extract_v3_assets.dart';
import 'package:zizhuan_core/legacy/extraction/src/corrections/corrections.dart';
import 'package:zizhuan_core/legacy/threads/src/commands/threads.dart';
import 'package:zizhuan_core/legacy/extraction/src/corrections/undo.dart';
import 'package:zizhuan_core/base/src/clock.dart';
import 'package:zizhuan_core/base/src/ids.dart';
import 'package:zizhuan_core/infra/src/db/database.dart';
import 'package:zizhuan_core/legacy/extraction/src/pipeline/runner.dart';
import 'package:zizhuan_core/infra/src/db/store.dart';
import 'package:zizhuan_core/legacy/extraction/src/projection/rebuild.dart';

import '../pipeline_test.dart' show FakeExtractor;
import 'package:zizhuan_core/assembly/assembly.dart';

const _parts = [
  '现在大三上学期了，月底要准备开题报告，',
  '还要找实习，争取在年前找到实习，',
  '昨天手指划伤了，切水果被刀口划到手指了，',
  '林晓陪着去诊所包扎照顾。',
];

void main() {
  setUpAll(tzdata.initializeTimeZones);
  late AppDb db;
  late Store s;
  late String card, thread;
  late CorrectionCommands corrections;
  late List<Row> original;
  setUp(() async {
    db = assembledDb(NativeDatabase.memory());
    s = assembledStore(db, FakeClock(DateTime.utc(2026,11,19,12).millisecondsSinceEpoch), newId: sequentialIds('regression'));
    corrections = CorrectionCommands(s);
    final fx = FakeExtractor();
    fx.script.add((text) => (error: null, raw: {
      'segments': [for (final part in _parts) {'text': part}],
      'people': [{'ref': 'p1', 'surface': '林晓', 'descriptor': ''}],
      'milestones': [], 'relations': [],
      'events': [for (var i=0;i<4;i++) {
        'segment': i, 'summary': ['准备开题报告','找实习，争取年内完成','手指划伤','陪同就医'][i],
        'tense': i < 2 ? 'ongoing' : 'past', 'self_project_hint': i < 2 ? 'possible' : 'none',
        'mentions': [if (i == 3) {'person': 'p1', 'role': 'participant'}],
        'time_mentions': [
          if (i == 0) {'surface': '现在大三上学期了', 'occurrence': 1, 'role': 'when', 'target': 'event'},
          if (i == 0) {'surface': '月底', 'occurrence': 1, 'role': 'deadline', 'target': 'event'},
          if (i == 1) {'surface': '在年前', 'occurrence': 1, 'role': 'deadline', 'target': 'event'},
          if (i == 2) {'surface': '昨天', 'occurrence': 1, 'role': 'when', 'target': 'event'},
        ],
      }],
    }));
    card = await cardCommands(s).writeCard(_parts.join());
    expect(await Runner(s,fx,extractV3Schema).runNext(),RunResult.done);
    original = await s.q('SELECT * FROM events WHERE card_id=? ORDER BY ordinal',[card]);
    thread = await ThreadCommands(s).createThread('准备开题报告');
    await ThreadCommands(s).linkThread(original.first['event_key'] as String,thread);
  });
  tearDown(() => db.close());
  Future<List<Row>> events() => s.q('SELECT * FROM events WHERE card_id=? ORDER BY ordinal',[card]);
  Row withoutSource(Row event) => {...event}..removeWhere((key,_) => key.startsWith('source_'));

  for (final sequence in ['split_undo','split_reset','merge_split_reset']) {
    test('0a $sequence 后 thread_link/event_summary 无待复核残留且原链接仍在', () async {
      final target=original[1]['event_key'] as String, previous=original.first['event_key'] as String;
      await ThreadCommands(s).linkThread(target,thread);
      await corrections.overrideSummary(card,target,'求职准备');
      if(sequence=='merge_split_reset') {
        await corrections.mergeWithNext(card,previous);
        await corrections.splitEvent(card,previous,_parts.first.length);
        await corrections.resetSegmentation(card);
      } else {
        final split=await corrections.splitEvent(card,target,_parts.first.length+_parts[1].indexOf('，')+1);
        if(sequence=='split_undo') {await UndoCommands(s).undo(split);} else {await corrections.resetSegmentation(card);}
      }
      expect(await s.q("SELECT id,target_kind FROM user_overrides WHERE card_id=? AND remap_state IN ('needs_review','orphaned')",[card]),isEmpty);
      expect((await s.q('SELECT summary FROM events WHERE event_key=?',[target])).single['summary'],'求职准备');
      expect((await s.q("SELECT thread_id FROM thread_event_links WHERE event_key=? AND state='linked'",[target])).single['thread_id'],thread);
    });
  }

  test('回归1：合并C与D后，未变的B事件逐列和模型路径一致，截止表达不当发生时间', () async {
    final before = original[1], key = before['event_key'] as String;
    expect(before['occurs_status'],'none');
    expect(before['occurrence_date'],'2026-11-19');
    final timesBefore = await s.q('SELECT span_start,span_end,surface,role,target FROM temporal_mentions WHERE event_key=? ORDER BY span_start',[key]);
    await corrections.mergeWithNext(card,original[2]['event_key'] as String);
    final after = (await events()).singleWhere((e) => e['event_key'] == key);
    expect(withoutSource(after),withoutSource(before));
    expect(await s.q('SELECT span_start,span_end,surface,role,target FROM temporal_mentions WHERE event_key=? ORDER BY span_start',[key]),timesBefore);
    await corrections.resetSegmentation(card);
    expect(withoutSource((await events())[1]),withoutSource(before));
  });

  test('回归2：拆分摘要来自各自原文，已有摘要覆盖优先，合并保留前一件摘要', () async {
    final a = original.first['event_key'] as String, at = _parts.first.indexOf('，') + 1;
    await corrections.splitEvent(card,a,at);
    final split = await events(), right = split[1]['event_key'] as String;
    expect(split.take(2).map((e) => e['summary']),['现在大三上学期了','月底要准备开题报告']);
    expect((await readInstantThreadHints(s,cardId:card)).singleWhere((h) => h.eventKey == right).title,'月底要准备开题报告');
    await corrections.overrideSummary(card,right,'准备开题材料');
    await rebuildProjection(s,card);
    expect((await events())[1]['summary'],'准备开题材料');
    final reset = await corrections.resetEvent(card,right,expectedRevision:1,expectedRunId:split[1]['source_run_id'] as String);
    expect((await events())[1]['summary'],'月底要准备开题报告');
    await UndoCommands(s).undo(reset);
    await corrections.mergeWithNext(card,a);
    expect((await events()).first['summary'],'现在大三上学期了');
    await corrections.resetSegmentation(card);
    await corrections.overrideSummary(card,a,'我的开题安排');
    await corrections.splitEvent(card,a,at);
    expect((await events()).take(2).map((e) => e['summary']),['我的开题安排','月底要准备开题报告']);
  });

  test('回归3：合并C后拆A再重置，恢复原四个模型key及A链接，新key退役，重置也可撤销', () async {
    final a = original.first['event_key'] as String;
    await corrections.mergeWithNext(card,original[2]['event_key'] as String);
    await corrections.splitEvent(card,a,_parts.first.indexOf('，')+1);
    final manual = await events(), fresh = manual[1]['event_key'] as String;
    final reset = await corrections.resetSegmentation(card);
    expect((await events()).map((e) => e['event_key']),original.map((e) => e['event_key']));
    expect((await s.q('SELECT state FROM event_identities WHERE event_key=?',[fresh])).single['state'],'retired');
    expect((await s.q('SELECT state FROM event_identities WHERE event_key=?',[original.last['event_key']])).single['state'],'active');
    expect((await s.q("SELECT event_key,thread_id FROM thread_event_links WHERE state='linked'")).single,{'event_key':a,'thread_id':thread});
    expect((await readInstantThreadHints(s,cardId:card)).any((h) => h.eventKey == a),isFalse);
    await rebuildProjection(s,card);
    expect((await events()).map((e) => e['event_key']),original.map((e) => e['event_key']));
    await UndoCommands(s).undo(reset);
    expect((await events()).map((e) => e['event_key']),manual.map((e) => e['event_key']));
    expect((await s.q('PRAGMA foreign_key_check')),isEmpty);
    expect(jsonDecode((await s.q("SELECT value_json FROM user_overrides WHERE target_kind='segmentation' AND revoked_utc_ms IS NULL")).single['value_json'] as String),contains('boundaries'));
  });
}
