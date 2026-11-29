import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:drift/native.dart';
import 'package:test/test.dart';
import 'package:timezone/data/latest.dart' as tzdata;
import 'package:zizhuan_core/legacy/extraction/src/ai/extract_v3_assets.dart';
import 'package:zizhuan_core/legacy/threads/src/commands/thread_calibration.dart';
import 'package:zizhuan_core/cards/src/cards.dart';
import 'package:zizhuan_core/legacy/threads/src/commands/threads.dart';
import 'package:zizhuan_core/legacy/extraction/src/corrections/undo.dart';
import 'package:zizhuan_core/base/src/clock.dart';
import 'package:zizhuan_core/base/src/ids.dart';
import 'package:zizhuan_core/infra/src/db/database.dart';
import 'package:zizhuan_core/legacy/extraction/src/pipeline/runner.dart';
import 'package:zizhuan_core/infra/src/db/store.dart';
import 'package:zizhuan_core/legacy/threads/src/pipeline/thread_context.dart';
import 'package:zizhuan_core/legacy/threads/src/pipeline/thread_jobs.dart';

import '../extraction/pipeline_test.dart' show FakeExtractor;
import 'resolution_test.dart' show FakeDecider,kind;
import 'package:zizhuan_core/infra/src/jobs/job_queue.dart';
import 'package:zizhuan_core/infra/src/calibration/calibration.dart';
import 'package:zizhuan_core/assembly/assembly.dart';

void main(){
  setUpAll(tzdata.initializeTimeZones);
  late AppDb db;late Store s;late CardCommands cards;late ThreadCommands threads;late FakeDecider decider;late Runner runner;
  setUp((){
    db=assembledDb(NativeDatabase.memory());
    s=assembledStore(db,FakeClock(DateTime.utc(2026,11,18,12).millisecondsSinceEpoch),newId:sequentialIds('cal'));
    cards=cardCommands(s);threads=ThreadCommands(s);decider=FakeDecider();
    runner=Runner(s,FakeExtractor(),extractV3Schema,threadDecider:decider);
  });
  tearDown(()=>db.close());

  bool selected(String card,String event,String task,String run)=>sha256.convert(utf8.encode('$card|$event|$task|$run')).bytes.first%20==0;
  Future<({String card,String event,String run})> decision({bool link=false,bool kind=false,String text='整理了新的数据。'}) async {
    for(var i=0;i<200;i++) {
      final card=await cards.writeCard(text);expect(await runner.runNext(),RunResult.done);
      final event=(await s.q('SELECT * FROM events WHERE card_id=?',[card])).single,key=event['event_key'] as String,run=event['source_run_id'] as String;
      if(selected(card,key,'thread_link',run)==link && selected(card,key,'thread_kind',run)==kind)return(card:card,event:key,run:run);
      await cards.deleteCard(card);
    }
    throw StateError('deterministic fixture did not find requested audit hash');
  }
  Future<List<Row>> audits()=>s.q("SELECT * FROM calibration_examples WHERE sample_kind='random_audit' ORDER BY rowid");
  Future<String> addAudit(String card,String event,String task,String? thread,String choice) async {
    final id=s.newId();
    await s.x('INSERT INTO calibration_examples(id,task,sample_kind,card_id,config_hash,model,model_choice,at_utc_ms) '
      "VALUES (?,?,'random_audit',?,?,'@cf/cloudflare/clef',?,?)",[id,task,card,calibrationConfigHash(threadResolutionVersion),calibrationModelChoice(event,thread,choice),s.now]);
    return id;
  }

  test('rejectPossible 一次纠正计数加一，新 model_choice 为 event/thread/choice JSON，配置按版本记录',() async{
    final id=await threads.createThread('课题');
    const text='整理了新的数据。';decider.choices[text]=(threadId:id,probability:.70);
    final d=await decision();expect(await runner.runThreadsNext(),JobRunResult.done);
    expect((await readCalibrationStats(s)).total,0);
    await threads.rejectPossible(d.event,id);
    final row=(await s.q('SELECT * FROM calibration_examples')).single;
    expect(row,allOf(containsPair('sample_kind','correction'),containsPair('task','thread_link'),containsPair('card_id',d.card),
        containsPair('config_hash',calibrationConfigHash(threadResolutionVersion)),containsPair('model_p',.70),containsPair('user_label','rejected')));
    expect(jsonDecode(row['model_choice'] as String),{'event':d.event,'thread':id,'choice':'possible'});
    final stats=await readCalibrationStats(s);
    expect([stats.corrections,stats.audits,stats.total],[1,0,1]);
    expect(stats.buckets.single.accuracy,isNull);
  });

  test('确定性命中的 none 判断写一个抽检，同来源重放不重复；别名命中不抽',() async{
    await threads.createThread('课题');
    const text='整理了新的数据。';decider.choices[text]=(threadId:null,probability:.91);
    final d=await decision(link:true);expect(await runner.runThreadsNext(),JobRunResult.done);
    final row=(await audits()).single;
    expect(jsonDecode(row['model_choice'] as String),{'event':d.event,'thread':null,'choice':'none'});
    expect(row,allOf(containsPair('model_p',.91),containsPair('model_confidence',null),containsPair('user_label',null)));
    await s.tx(() async{await enqueueThreadResolution(s,d.card);});
    expect(await runner.runThreadsNext(),JobRunResult.done);
    expect(await audits(),[row]);
    final alias=await decision(kind:true,text:'课题有了新结果。');
    final calls=decider.chooseCalls;expect(await runner.runThreadsNext(),JobRunResult.done);
    expect(decider.chooseCalls,calls);
    expect(await s.q("SELECT * FROM calibration_examples WHERE card_id=?",[alias.card]),isEmpty);
    expect(await audits(),[row]);
  });

  test('抽检后否定 possible 回填 wrong 并降低桶准确率，撤销只移除纠正、恢复原抽检',() async{
    final id=await threads.createThread('课题');
    const text='整理了新的数据。';decider.choices[text]=(threadId:id,probability:.70);
    final d=await decision(link:true);await runner.runThreadsNext();
    final audit=(await audits()).single;
    expect((await readCalibrationStats(s)).buckets.single.accuracy,1);
    final command=await threads.rejectPossible(d.event,id);
    expect((await audits()).single,{...audit,'user_label':'wrong'});
    final wrong=await readCalibrationStats(s);
    expect([wrong.corrections,wrong.audits,wrong.total],[1,1,2]);
    expect(wrong.buckets.single,allOf(predicate<CalibrationBucket>((b)=>b.samples==2&&b.audits==1&&b.accuracy==0)));
    await UndoCommands(s).undo(command);
    expect(await audits(),[audit]);
    final restored=await readCalibrationStats(s);
    expect([restored.corrections,restored.audits,restored.total],[0,1,1]);
    expect(restored.buckets.single.accuracy,1);
    expect(await runner.runThreadsNext(),JobRunResult.done);
    expect(await audits(),[audit]);
    final confirm=await threads.confirmPossible(d.event,id);
    expect((await audits()).single['user_label'],'wrong');
    await UndoCommands(s).undo(confirm);
    expect(await audits(),[audit]);
  });

  test('真实分类抽检保存 kind 概率和 confidence，改分类回填同目标，撤销恢复',() async{
    final id=await threads.createThread('课题');
    final d=await decision(kind:true);await runner.runThreadsNext();
    final audit=(await audits()).single;
    expect(jsonDecode(audit['model_choice'] as String),{'event':d.event,'thread':id,'choice':'progress'});
    expect(audit,allOf(containsPair('task','thread_kind'),containsPair('model_p',.9),containsPair('model_confidence',.79)));
    final command=await threads.linkThread(d.event,id,kind:'mention');
    expect((await audits()).single,{...audit,'user_label':'wrong'});
    final correction=(await s.q("SELECT * FROM calibration_examples WHERE sample_kind='correction'")).single;
    expect(jsonDecode(correction['model_choice'] as String),{'event':d.event,'thread':id,'choice':'progress'});
    await UndoCommands(s).undo(command);expect(await audits(),[audit]);
  });

  test('统计总数和任务/模型/配置分桶，按样本量降序，空抽检 accuracy=null，未到150也返回桶',() async{
    final empty=await readCalibrationStats(s);expect(empty.total,0);expect(empty.buckets,isEmpty);
    Future<void> add(String task,String? model,String config,String sample,String? label) =>s.x(
      'INSERT INTO calibration_examples(id,task,sample_kind,config_hash,model,model_choice,user_label,at_utc_ms) VALUES (?,?,?,?,?,?,?,?)',
      [s.newId(),task,sample,config,model,calibrationModelChoice('e',null,'none'),label,s.now]);
    await add('thread_link','m','a','random_audit',null);await add('thread_link','m','a','random_audit',null);
    await add('thread_link','m','a','random_audit','wrong');await add('thread_link','m','a','correction','rejected');
    await add('thread_kind','m','b','random_audit',null);await add('person_resolve',null,'old','correction','P');
    final stats=await readCalibrationStats(s);
    expect([stats.corrections,stats.audits,stats.total],[2,4,6]);expect(stats.buckets,hasLength(3));
    expect(stats.buckets.first,(task:'thread_link',model:'m',configHash:'a',samples:4,audits:3,accuracy:2/3));
    expect(stats.buckets.singleWhere((b)=>b.task=='thread_kind').accuracy,1);
    final noAudits=stats.buckets.singleWhere((b)=>b.task=='person_resolve');
    expect(noAudits.model,isNull);expect(noAudits.audits,0);expect(noAudits.accuracy,isNull);
  });

  test('同事件 progress/mention 抽检，mention 改 progress 只标错 mention，撤销按原人工值恢复',() async{
    final id=await threads.createThread('课题'),other=await threads.createThread('另一事项');
    const text='整理了新的数据。';decider.kinds[text]=kind('mention');
    final d=await decision();await runner.runThreadsNext();
    final progress=await addAudit(d.card,d.event,'thread_kind',id,'progress');
    final mention=await addAudit(d.card,d.event,'thread_kind',id,'mention');
    await addAudit(d.card,d.event,'thread_kind',other,'mention');
    await addAudit(d.card,'other-event','thread_kind',id,'mention');
    await addAudit(d.card,d.event,'thread_link',id,'linked');
    final before=await audits();
    final command=await threads.linkThread(d.event,id,kind:'progress');
    final changed=await audits();
    expect(changed.singleWhere((r)=>r['id']==mention)['user_label'],'wrong');
    expect(changed.singleWhere((r)=>r['id']==progress)['user_label'],isNull);
    expect(changed.where((r)=>r['user_label']=='wrong').map((r)=>r['id']),[mention]);
    await UndoCommands(s).undo(command);
    expect(await audits(),before);
  });

  test('手动归入纠正 none 与其它线抽检但保留匹配的判断，单个/批量/确认 possible 均可撤销',() async{
    final a=await threads.createThread('课题'),b=await threads.createThread('其它');
    const text='整理了新的数据。';decider.choices[text]=(threadId:null,probability:.9);
    final d=await decision();await runner.runThreadsNext();
    final none=await addAudit(d.card,d.event,'thread_link',null,'none');
    final elsewhere=await addAudit(d.card,d.event,'thread_link',b,'linked');
    final matching=await addAudit(d.card,d.event,'thread_link',a,'linked');
    final before=await audits();
    Future<void> assertCorrected(String command) async {
      final current=await audits();
      expect(current.singleWhere((r)=>r['id']==none)['user_label'],'wrong');
      expect(current.singleWhere((r)=>r['id']==elsewhere)['user_label'],'wrong');
      expect(current.singleWhere((r)=>r['id']==matching)['user_label'],isNull);
      expect(await s.q("SELECT * FROM calibration_examples WHERE sample_kind='correction'"),hasLength(1));
      await UndoCommands(s).undo(command);
      expect(await audits(),before);
      expect(await s.q("SELECT * FROM calibration_examples WHERE sample_kind='correction'"),isEmpty);
    }
    await assertCorrected(await threads.linkThread(d.event,a));
    await assertCorrected(await threads.linkThreadMany([d.event],a,expectedRevision:1));
    decider.choices[text]=(threadId:a,probability:.7);
    await s.tx(() async{await enqueueThreadResolution(s,d.card);});await runner.runThreadsNext();
    await assertCorrected(await threads.confirmPossible(d.event,a));
  });

  test('软删除卡不计入校准统计但样本行保留，NULL card_id 照常计数，恢复后原桶完整回来',() async{
    final id=await threads.createThread('课题');
    const text='整理了新的数据。';decider.choices[text]=(threadId:id,probability:.7);
    final d=await decision();await runner.runThreadsNext();
    await addAudit(d.card,d.event,'thread_link',id,'possible');
    await threads.rejectPossible(d.event,id);
    await s.x("INSERT INTO calibration_examples(id,task,sample_kind,config_hash,user_label,at_utc_ms) VALUES (?,'occasion','random_audit','global',NULL,?)",[s.newId(),s.now]);
    final rows=await s.q('SELECT * FROM calibration_examples ORDER BY rowid');
    final before=await readCalibrationStats(s);
    expect([before.corrections,before.audits,before.total],[1,2,3]);
    expect(before.buckets.singleWhere((b)=>b.task=='thread_link').accuracy,0);
    await cards.deleteCard(d.card);
    final deleted=await readCalibrationStats(s);
    expect([deleted.corrections,deleted.audits,deleted.total],[0,1,1]);
    expect(deleted.buckets.single.task,'occasion');expect(deleted.buckets.single.accuracy,1);
    expect(await s.q('SELECT * FROM calibration_examples ORDER BY rowid'),rows);
    await cards.restoreCard(d.card);
    final restored=await readCalibrationStats(s);
    expect([restored.corrections,restored.audits,restored.total],[before.corrections,before.audits,before.total]);
    expect(restored.buckets,before.buckets);
    expect(await s.q('SELECT * FROM calibration_examples ORDER BY rowid'),rows);
  });
}
