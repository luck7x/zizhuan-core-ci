import 'dart:convert';

import '../../../../base/src/text/spans.dart';
import '../domain/event_time_value.dart';
import 'card_edits.dart';
import '../../../threads/src/commands/threads.dart';

export 'card_edits.dart';
import '../../../../base/src/text/text_mapping.dart';
import '../../../../infra/src/db/store.dart';
import '../../../../people/src/commands/person_overrides.dart';
import '../../../../people/src/projection/mention_overrides.dart';
import '../../../../people/src/projection/people.dart';
import '../../../../people/src/projection/person_signatures.dart';
import '../projection/rebuild.dart';
import '../projection/person_input_from_extract.dart';
import '../projection/segmentation.dart';
import 'affected_cards.dart';
import '../../../../infra/src/commands/command_log.dart';

typedef MentionTarget = ({String eventKey, String selector});
typedef EventTime = ({String date, String precision, int? startMin, int? endMin});
typedef _Target = ({MentionTarget target, TextAnchor anchor, MentionDraft object});

class CorrectionCommands {
  CorrectionCommands(this.s);
  final Store s;

  Future<String> applyCardEdit(CardEditProposal proposal) => s.tx(() async {
    final card = await _optionalCard(proposal.cardId,proposal.expectedRevision,proposal.expectedRunId);
    if (proposal.ops.isEmpty) throw CommandRejected('empty');
    final checked = <({CardEditOp op, Row event, List<_Target> mentions})>[];
    for (final op in proposal.ops) {
      Row event;
      try {event = await _event(proposal.cardId,op.eventKey,proposal.expectedRevision,proposal.expectedRunId);} catch (_) {throw CommandRejected('stale');}
      for (final key in op.targets) {
        try {await _event(proposal.cardId,key,proposal.expectedRevision,proposal.expectedRunId);} catch (_) {throw CommandRejected('stale');}
      }
      final fields=op.fields;
      final targets=<_Target>[];
      if (fields['personId'] is String) {
        final active = op.op == 'mention_add' ? ' AND confirmed_utc_ms IS NOT NULL AND merged_into IS NULL AND archived_utc_ms IS NULL' : '';
        if ((await s.q('SELECT 1 FROM people WHERE id=?$active',[fields['personId']])).isEmpty) throw CommandRejected('stale');
      }
      if (op.op=='mention_role'||op.op=='mention_remove') {
        final rows=await s.q('SELECT selectors FROM mentions WHERE event_key=? AND ((person_id IS NOT NULL AND person_id=?) OR '
          '(pending_person_key IS NOT NULL AND pending_person_key=?))',[op.eventKey,fields['personId'],fields['pendingKey']]);
        if(rows.isEmpty)throw CommandRejected('stale');
        final selectors={for(final row in rows)...(jsonDecode(row['selectors'] as String) as List).cast<String>()};
        try {targets.addAll(await _targets(card,[for(final selector in selectors)(eventKey:op.eventKey,selector:selector)]));} catch(_){throw CommandRejected('stale');}
      }
      if(fields['threadId'] is String) {
        if((await s.q('SELECT 1 FROM threads WHERE id=? AND archived_utc_ms IS NULL',[fields['threadId']])).isEmpty)throw CommandRejected('stale');
        if(op.op=='unlink_thread'&&(await s.q("SELECT 1 FROM thread_event_links WHERE event_key=? AND thread_id=? AND state='linked'",[op.eventKey,fields['threadId']])).isEmpty)throw CommandRejected('stale');
      }
      if(op.op=='split') {
        final parts=(fields['fragments'] as List).cast<String>(), text=(card['content'] as String).substring(event['span_start'] as int,event['span_end'] as int);
        if(parts.length<2||parts.any((p)=>p.isEmpty)||parts.join()!=text)throw CommandRejected('stale');
        var at=event['span_start'] as int;
        for(final part in parts.take(parts.length-1)) {at+=part.length;if(!graphemeBoundaries(card['content'] as String).contains(at)||
          !RegExp(r'[，,、；;：:。！？!?…\r\n]').hasMatch((card['content'] as String).substring(at-1,at))) {
          throw CommandRejected('stale');
        }}
      }
      if(op.op=='merge') {
        final keys=(fields['eventKeys'] as List).cast<String>();
        if(keys.length!=2)throw CommandRejected('stale');
        final next=await _event(proposal.cardId,keys.last,proposal.expectedRevision,proposal.expectedRunId);
        if(event['span_end']!=next['span_start'])throw CommandRejected('stale');
      }
      checked.add((op:op,event:event,mentions:targets));
    }
    for(var i=0;i<checked.length;i++){for(var j=i+1;j<checked.length;j++){
      if((checked[i].op.structural||checked[j].op.structural)&&checked[i].op.targets.intersection(checked[j].op.targets).isNotEmpty)throw CommandRejected('stale');
    }}
    final command=await CommandJournal(s).record('applyCardEdit',cardId:proposal.cardId,expectedRevision:proposal.expectedRevision);
    if(checked.any((item)=>item.op.structural)) {
      final events=await s.q('SELECT event_key,span_start,span_end FROM events WHERE card_id=? ORDER BY span_start',[proposal.cardId]);
      final extract=jsonDecode((await s.q("SELECT payload_json FROM run_outputs WHERE run_id=? AND stage='extract'",[proposal.expectedRunId])).single['payload_json'] as String) as Map;
      final time=jsonDecode((await s.q("SELECT payload_json FROM run_outputs WHERE run_id=? AND stage='time'",[proposal.expectedRunId])).single['payload_json'] as String) as Map;
      final layout=await effectiveSegmentation(s,card,extract,time);
      final defaults={for(final e in (layout.extract['events'] as List).cast<Map>())e['segment']:e['summary']};
      final summaries={for(var i=0;i<events.length;i++)events[i]['event_key']:defaults[i]};
      for(final item in checked.where((i)=>i.op.structural)) {
        final op=item.op,index=events.indexWhere((e)=>e['event_key']==op.eventKey);
        if(op.op=='split') {
          var start=events[index]['span_start'] as int;
          final replacements=<Row>[];
          for(final part in (op.fields['fragments'] as List).cast<String>()) {
            replacements.add({'event_key':replacements.isEmpty?op.eventKey:s.newId(),'span_start':start,'span_end':start+part.length,'summary':segmentSummary(part)});start+=part.length;
          }
          events.replaceRange(index,index+1,replacements);
        } else {
          events[index]={...events[index],'span_end':events[index+1]['span_end'],'summary':summaries[op.eventKey]};events.removeAt(index+1);
        }
      }
      await _writeSegmentation(card,'applyCardEdit',events,commandId:command);
    }
    for(final item in checked.where((i)=>!i.op.structural)) {
      final op=item.op,fields=op.fields,event={...item.event,'content':card['content'],'revision':card['revision']};
      switch(op.op) {
        case 'summary': case 'tense': case 'time':
          final kind=op.op=='summary'?'event_summary':op.op=='tense'?'event_tense':'event_time';
          final value=op.op=='time'?_timeValue((date:fields['date'] as String,precision:fields['precision'] as String,startMin:fields['start_min'] as int?,endMin:fields['end_min'] as int?)):fields;
          await _setEvent(proposal.cardId,op.eventKey,kind,value,proposal.expectedRevision,proposal.expectedRunId,commandId:command,rebuild:false);
        case 'mention_role': case 'mention_remove':
          for(final target in item.mentions) {
            for(final row in await _matchingRows(proposal.cardId,target.target)) {if(row['operation']=='reset')await CommandJournal(s).revoke(personOverrideTable,row['id'] as String,command);}
            await _insert(command,proposal.cardId,target.target,proposal.expectedRevision,'mention',target.anchor,op.op=='mention_remove'?'delete':'set',
              op.op=='mention_remove'?{}:{'role':fields['role']});
          }
        case 'mention_add':
          await _insert(command,proposal.cardId,(eventKey:op.eventKey,selector:'person:${fields['personId']}'),proposal.expectedRevision,'mention_add',
            TextAnchor.at(card['content'] as String,item.event['span_start'] as int,item.event['span_end'] as int),'add',{'person_id':fields['personId'],'role':fields['role']});
        case 'link_thread': case 'unlink_thread': case 'create_thread':
          await ThreadCommands(s).applyCardEditLink(command,event,threadId:fields['threadId'] as String?,createTitle:fields['title'] as String?,unlink:op.op=='unlink_thread');
        default: throw CommandRejected('stale');
      }
    }
    await rebuildProjection(s,proposal.cardId);
    return command;
  });

  Future<String> overrideSummary(String cardId, String eventKey, String summary,
      {int? expectedRevision, String? expectedRunId}) async {
    if (summary.trim().isEmpty) throw CommandRejected('empty');
    return _setEvent(cardId, eventKey, 'event_summary', {'summary': summary.trim()}, expectedRevision, expectedRunId);
  }

  Future<String> splitEvent(String cardId, String eventKey, int at, {int? expectedRevision, String? expectedRunId}) => s.tx(() async {
    final card = await _optionalCard(cardId, expectedRevision, expectedRunId);
    final event = await _event(cardId, eventKey, card['revision'] as int, card['current_run_id'] as String);
    final text = card['content'] as String;
    if (at <= (event['span_start'] as int) || at >= (event['span_end'] as int) ||
        !graphemeBoundaries(text).contains(at) || !RegExp(r'[，,、；;：:。！？!?…\r\n]').hasMatch(text.substring(at - 1, at))) {
      throw CommandRejected('bad_boundary');
    }
    final events = await s.q('SELECT event_key,span_start,span_end FROM events WHERE card_id=? ORDER BY span_start', [cardId]);
    final index = events.indexWhere((e) => e['event_key'] == eventKey);
    events[index] = {...events[index], 'span_end': at, 'summary': segmentSummary(text.substring(event['span_start'] as int, at))};
    events.insert(index + 1, {'event_key': s.newId(), 'span_start': at, 'span_end': event['span_end'],
      'summary': segmentSummary(text.substring(at, event['span_end'] as int))});
    return _writeSegmentation(card, 'splitEvent', events);
  });

  Future<String> mergeWithNext(String cardId, String eventKey, {int? expectedRevision, String? expectedRunId}) => s.tx(() async {
    final card = await _optionalCard(cardId, expectedRevision, expectedRunId);
    await _event(cardId, eventKey, card['revision'] as int, card['current_run_id'] as String);
    final events = await s.q('SELECT event_key,span_start,span_end FROM events WHERE card_id=? ORDER BY span_start', [cardId]);
    final index = events.indexWhere((e) => e['event_key'] == eventKey);
    if (index == events.length - 1) throw CommandRejected('no_next');
    if (events[index]['span_end'] != events[index + 1]['span_start']) throw CommandRejected('bad_boundary');
    final extract = jsonDecode((await s.q("SELECT payload_json FROM run_outputs WHERE run_id=? AND stage='extract'", [card['current_run_id']])).single['payload_json'] as String) as Map;
    final time = jsonDecode((await s.q("SELECT payload_json FROM run_outputs WHERE run_id=? AND stage='time'", [card['current_run_id']])).single['payload_json'] as String) as Map;
    final layout = await effectiveSegmentation(s, card, extract, time);
    final defaults = (layout.extract['events'] as List).cast<Map>().singleWhere((e) => e['segment'] == index);
    events[index] = {...events[index], 'span_end': events[index + 1]['span_end'], 'summary': defaults['summary']};
    events.removeAt(index + 1);
    return _writeSegmentation(card, 'mergeWithNext', events);
  });

  Future<String> resetSegmentation(String cardId, {int? expectedRevision, String? expectedRunId}) => s.tx(() async {
    final card = await _optionalCard(cardId, expectedRevision, expectedRunId);
    return _writeSegmentation(card, 'resetSegmentation', null);
  });

  Future<Row> _optionalCard(String id, int? revision, String? run) async {
    final card = await _currentCard(id);
    if ((revision != null && card['revision'] != revision) || (run != null && card['current_run_id'] != run)) throw CommandRejected('stale');
    return card;
  }

  Future<void> _restoreModelIdentities(Row card, Row? previous) async {
    Map? baseline;
    final visited = <String>{};
    // 沿现有逆操作快照回到本次人工分段链之前，恢复被合并退役的模型身份；不从拆小后的活动锚点重新猜 key。
    while (previous != null && previous['origin_command_id'] is String && visited.add(previous['id'] as String)) {
      final commands = await s.q('SELECT args_json FROM command_log WHERE id=?', [previous['origin_command_id']]);
      if (commands.isEmpty) break;
      final args = jsonDecode(commands.single['args_json'] as String) as Map;
      final snapshot = args['segmentationUndo'] as Map?;
      if (snapshot == null) break;
      baseline = snapshot;
      previous = null;
      for (final state in (snapshot['overrideStates'] as List).cast<Map>()) {
        if (!const {'ok','remapped'}.contains(state['remap_state'])) continue;
        final rows = await s.q("SELECT * FROM user_overrides WHERE id=? AND target_kind='segmentation'", [state['id']]);
        if (rows.isNotEmpty) { previous = rows.single; break; }
      }
    }
    if (baseline == null) return;
    final identities = (baseline['identities'] as List).cast<Map>();
    final active = identities.where((r) => r['state'] == 'active').toList()
      ..sort((a,b) => (a['anchor_start'] as int).compareTo(b['anchor_start'] as int));
    if (active.map((r) => r['anchor_text'] as String).join() != card['content']) return;
    await s.x("UPDATE event_identities SET state='retired' WHERE card_id=?", [card['id']]);
    for (final row in identities) {
      const fields = ['anchor_start','anchor_end','anchor_text','anchor_before','anchor_after','state'];
      await s.x('UPDATE event_identities SET anchor_revision=?,${fields.map((f) => '$f=?').join(',')} WHERE event_key=?',
        [card['revision'], ...fields.map((f) => row[f]), row['event_key']]);
    }
    for (final row in (baseline['overrideStates'] as List).cast<Map>()) {
      await s.x('UPDATE user_overrides SET remap_state=? WHERE id=? AND revoked_utc_ms IS NULL', [row['remap_state'],row['id']]);
    }
    await restorePersonOverrideStates(s, [...(baseline['overrideStates'] as List).cast<Map>(), ...(baseline['personOverrideStates'] as List? ?? const []).cast<Map>()]);
    // 后来仅针对某个子段写的覆盖不能扩张为整个模型段；原来整段的覆盖锚点一致，继续保留。
    await s.x("UPDATE user_overrides SET remap_state='needs_review' WHERE card_id=? AND revoked_utc_ms IS NULL AND remap_state IN ('ok','remapped') "
      "AND target_kind IN ('event_time','event_tense','event_summary','thread_link') AND anchor_start IS NOT NULL AND EXISTS ("
      "SELECT 1 FROM event_identities i WHERE i.event_key=user_overrides.event_key AND i.state='active' "
      "AND (i.anchor_start<>user_overrides.anchor_start OR i.anchor_end<>user_overrides.anchor_end))", [card['id']]);
  }

  Future<String> _writeSegmentation(Row card, String kind, List<Row>? events, {String? commandId}) async {
    final cardId = card['id'] as String, text = card['content'] as String, journal = CommandJournal(s);
    final previous = (await s.q("SELECT * FROM user_overrides WHERE card_id=? AND target_kind='segmentation' AND revoked_utc_ms IS NULL "
      "AND remap_state IN ('ok','remapped') ORDER BY created_utc_ms DESC,id DESC", [cardId])).firstOrNull;
    final defaults = <String, String>{};
    if (previous != null) {
      final value = jsonDecode(previous['value_json'] as String) as Map;
      for (final boundary in (value['boundaries'] as List).cast<Map>()) {
        if (boundary['summary'] is String) defaults[boundary['event_key'] as String] = boundary['summary'] as String;
      }
    }
    final snapshot = {
      'segmentationUndo': {
        'identities': await s.q('SELECT * FROM event_identities WHERE card_id=?', [cardId]),
        'overrideStates': await s.q('SELECT id,remap_state FROM user_overrides WHERE card_id=? AND revoked_utc_ms IS NULL', [cardId]),
        'personOverrideStates': await personOverrideStates(s, cardId),
      },
    };
    final command = commandId ?? await journal.record(kind, cardId: cardId, expectedRevision: card['revision'] as int, args: snapshot);
    if (commandId != null) {
      final args = (jsonDecode((await s.q('SELECT args_json FROM command_log WHERE id=?', [command])).single['args_json'] as String) as Map).cast<String,Object?>();
      await journal.updateArgs(command, {...args, ...snapshot});
    }
    for (final old in await s.q("SELECT id FROM user_overrides WHERE card_id=? AND target_kind='segmentation' AND revoked_utc_ms IS NULL", [cardId])) {
      await journal.revoke('user_overrides', old['id'] as String, command);
    }
    if (events != null) {
      await journal.insertOwned('user_overrides', command, {'id': s.newId(), 'card_id': cardId, 'base_revision': card['revision'],
        'target_kind': 'segmentation', 'operation': 'set', 'value_json': jsonEncode({'boundaries': [for (final event in events)
          () {
            final anchor = TextAnchor.at(text, event['span_start'] as int, event['span_end'] as int);
            return {'event_key': event['event_key'], 'anchor_start': anchor.start, 'anchor_end': anchor.end, 'anchor_text': anchor.text,
              'anchor_before': anchor.before, 'anchor_after': anchor.after,
              if ((event['summary'] ?? defaults[event['event_key']]) is String) 'summary': event['summary'] ?? defaults[event['event_key']]};
          }(),
        ]}), 'created_utc_ms': s.now});
    } else {
      await _restoreModelIdentities(card, previous);
    }
    await rebuildProjection(s, cardId);
    return command;
  }

  Future<String> deleteMilestone(String factKey) => _deleteFact(factKey, 'milestone');

  Future<String> rejectRelation(String factKey) => _deleteFact(factKey, 'relation');

  Future<String> _deleteFact(String factKey, String kind) => s.tx(() async {
    final table = kind == 'milestone' ? 'milestones' : 'relations';
    final rows = await s.q('SELECT f.*, c.revision, p.source_event_key FROM fact_identities f '
        'JOIN $table p ON p.fact_key=f.fact_key JOIN cards c ON c.id=f.card_id JOIN events e ON e.event_key=p.source_event_key '
        "WHERE f.fact_key=? AND f.kind=? AND f.state='active' AND c.deleted_utc_ms IS NULL AND e.source_revision=c.revision", [factKey, kind]);
    if (rows.isEmpty) throw CommandRejected('stale');
    final fact = rows.single, journal = CommandJournal(s);
    final id = await journal.record(kind == 'milestone' ? 'deleteMilestone' : 'rejectRelation', cardId: fact['card_id'] as String,
        expectedRevision: fact['revision'] as int, args: {'factKey': factKey, 'signature': fact['signature']});
    await journal.insertOwned('user_overrides', id, {
      'id': s.newId(), 'card_id': fact['card_id'], 'base_revision': fact['revision'], 'target_kind': kind,
      'event_key': fact['source_event_key'], 'fact_key': factKey, 'operation': 'delete', 'created_utc_ms': s.now,
    });
    final rule = {'id': s.newId(), 'kind': kind, 'rule_key': fact['signature'], 'rejected_utc_ms': s.now};
    if ((await s.q('SELECT 1 FROM rejection_rules WHERE kind=? AND rule_key=? AND revoked_utc_ms IS NULL', [kind, fact['signature']])).isEmpty) {
      await journal.insertOwned('rejection_rules', id, rule);
    }
    final affected = AffectedCards()..cards.add(fact['card_id'] as String);
    affected.collect('rejection_rules', rule);
    await affected.rebuild(s);
    return id;
  });

  Future<String> overrideEventTime(String cardId, String eventKey, EventTime time,
      {required int expectedRevision, required String expectedRunId}) async {
    return _setEvent(cardId, eventKey, 'event_time', _timeValue(time), expectedRevision, expectedRunId);
  }

  Future<String> overrideTense(String cardId, String eventKey, String tense,
      {required int expectedRevision, required String expectedRunId}) async {
    if (!const {'past', 'ongoing', 'planned', 'unknown'}.contains(tense)) throw CommandRejected('invalid_value');
    return _setEvent(cardId, eventKey, 'event_tense', {'tense': tense}, expectedRevision, expectedRunId);
  }

  Future<String> resetEvent(String cardId, String eventKey,
      {required int expectedRevision, required String expectedRunId}) => s.tx(() async {
    await _card(cardId, expectedRevision, expectedRunId);
    await _event(cardId, eventKey, expectedRevision, expectedRunId);
    final rows = await s.q("SELECT id FROM user_overrides WHERE card_id=? AND event_key=? AND target_kind IN ('event_time','event_tense','event_summary') AND revoked_utc_ms IS NULL", [cardId, eventKey]);
    final id = await CommandJournal(s).record('resetEvent', cardId: cardId, expectedRevision: expectedRevision,
        args: {'eventKey': eventKey, 'expectedRunId': expectedRunId});
    for (final row in rows) { await CommandJournal(s).revoke('user_overrides', row['id'] as String, id); }
    await rebuildProjection(s, cardId);
    return id;
  });

  Map<String, Object?> _timeValue(EventTime time) {
    final value = eventTimeValue(time);
    if (value == null) throw CommandRejected('invalid_value');
    return value;
  }

  Future<String> _setEvent(String cardId, String eventKey, String kind, Map<String, Object?> fields, int? expectedRevision, String? expectedRunId, {String? commandId, bool rebuild = true}) => s.tx(() async {
    final card = await _optionalCard(cardId, expectedRevision, expectedRunId);
    final revision = card['revision'] as int, run = card['current_run_id'] as String;
    final event = await _event(cardId, eventKey, revision, run);
    final anchor = TextAnchor.at(card['content'] as String, event['span_start'] as int, event['span_end'] as int);
    final id = commandId ?? await CommandJournal(s).record(kind == 'event_time' ? 'overrideEventTime' : kind == 'event_summary' ? 'overrideSummary' : 'overrideTense', cardId: cardId, expectedRevision: revision,
        args: {'eventKey': eventKey, 'value': fields, 'expectedRunId': run});
    await CommandJournal(s).insertOwned('user_overrides', id, {
      'id': s.newId(), 'card_id': cardId, 'event_key': eventKey, 'base_revision': revision, 'target_kind': kind,
      'anchor_start': anchor.start, 'anchor_end': anchor.end, 'anchor_text': anchor.text, 'anchor_before': anchor.before, 'anchor_after': anchor.after,
      'operation': 'set', 'value_json': jsonEncode(fields), 'created_utc_ms': s.now,
    });
    if (rebuild) await rebuildProjection(s, cardId);
    return id;
  });

  Future<String> overrideMention(String cardId, List<MentionTarget> targets,
      {String? personId, String? role, bool delete = false, required int expectedRevision, required String expectedRunId}) => s.tx(() async {
    if (targets.isEmpty) throw CommandRejected('not_found');
    if ((role != null && !const {'participant', 'mentioned'}.contains(role)) ||
        (delete && (personId != null || role != null)) || (!delete && personId == null && role == null)) {
      throw CommandRejected('not_found');
    }
    final card = await _card(cardId, expectedRevision, expectedRunId);
    final selected = await _targets(card, targets);
    final signatures = await readPersonSignatures(s, cardId);
    final fields = <String, Object?>{if (personId != null) 'person_id': _person(signatures, personId), 'role': ?role};
    final id = await CommandJournal(s).record('overrideMention', cardId: cardId, expectedRevision: expectedRevision,
        args: {'targets': _jsonTargets(selected), 'fields': fields, 'delete': delete, 'expectedRunId': expectedRunId});
    for (final item in selected) {
      // 后续修改作废同一定位目标的 reset 标记，复用 origin/revoked_by 的 later_changes 链。
      for (final row in await _matchingRows(cardId, item.target)) {
        if (row['operation'] == 'reset') await CommandJournal(s).revoke(personOverrideTable, row['id'] as String, id);
      }
      await _insert(id, cardId, item.target, expectedRevision, 'mention', item.anchor, delete ? 'delete' : 'set', fields);
    }
    await rebuildProjection(s, cardId);
    return id;
  });

  Future<String> addMention(String cardId, String eventKey, String personId, String role,
      {required int expectedRevision, required String expectedRunId}) => s.tx(() async {
    if (!const {'participant', 'mentioned'}.contains(role)) throw CommandRejected('not_found');
    final card = await _card(cardId, expectedRevision, expectedRunId);
    final event = await _event(cardId, eventKey, expectedRevision, expectedRunId);
    final person = _person(await readPersonSignatures(s, cardId), personId);
    final id = await CommandJournal(s).record('addMention', cardId: cardId, expectedRevision: expectedRevision,
        args: {'eventKey': eventKey, 'personId': person, 'role': role, 'expectedRunId': expectedRunId});
    await _insert(id, cardId, (eventKey: eventKey, selector: 'person:$person'), expectedRevision, 'mention_add',
        TextAnchor.at(card['content'] as String, event['span_start'] as int, event['span_end'] as int), 'add', {'person_id': person, 'role': role});
    await rebuildProjection(s, cardId);
    return id;
  });

  Future<String> resetOverrides(String cardId, List<MentionTarget> targets,
      {required int expectedRevision, required String expectedRunId}) => s.tx(() async {
    if (targets.isEmpty) throw CommandRejected('not_found');
    final card = await _card(cardId, expectedRevision, expectedRunId);
    final plan = await _resetPlan(card, targets);
    final id = await CommandJournal(s).record('resetOverrides', cardId: cardId, expectedRevision: expectedRevision,
        args: {'targets': _jsonTargets(plan.targets), 'expectedRunId': expectedRunId, 'clearedOverrideIds': plan.cleared.map((o) => o['id']).toList()});
    for (final row in plan.cleared) { await CommandJournal(s).revoke(personOverrideTable, row['id'] as String, id); }
    for (final item in plan.targets) {
      await _insert(id, cardId, item.target, expectedRevision, 'mention', item.anchor, 'reset', const {});
    }
    final affected = AffectedCards()..cards.add(cardId);
    for (final effect in plan.effects) {
      affected.collect(effect.table, effect.row);
      await CommandJournal(s).revoke(effect.table, effect.row[commandRowKey(effect.table)] as String, id);
    }
    await affected.rebuild(s);
    return id;
  });

  /// kind：person_alias、拒绝规则 kind（如 not_a_person）、user_relation；key 为规范写法或关系键。
  Future<List<({String kind, String key})>> previewReset(String cardId, List<MentionTarget> targets) => s.tx(() async {
    if (targets.isEmpty) throw CommandRejected('not_found');
    final card = await _currentCard(cardId), plan = await _resetPlan(card, targets);
    final result = <({String kind, String key})>{};
    for (final effect in plan.effects) {
      result.add(switch (effect.table) {
        'person_aliases' => (kind: 'person_alias', key: effect.row['alias_norm'] as String),
        'rejection_rules' => (kind: effect.row['kind'] as String, key: effect.row['rule_key'] as String),
        _ => (kind: 'user_relation', key: effect.row['relation_key'] as String),
      });
    }
    return result.toList()..sort((a, b) => a.kind == b.kind ? a.key.compareTo(b.key) : a.kind.compareTo(b.kind));
  });

  Future<String> discardOverride(String cardId, List<String> overrideIds) => s.tx(() async {
    if (overrideIds.isEmpty) throw CommandRejected('not_found');
    final cards = await s.q('SELECT * FROM cards WHERE id=? AND deleted_utc_ms IS NULL', [cardId]);
    if (cards.isEmpty) throw CommandRejected('stale');
    final rows = <({String table, Row row})>[];
    for (final id in overrideIds.toSet()) {
      final found = [
        for (final table in const ['user_overrides', personOverrideTable])
          for (final r in await s.q('SELECT * FROM $table WHERE id=? AND card_id=? AND revoked_utc_ms IS NULL', [id, cardId])) (table: table, row: r),
      ];
      if (found.isEmpty) throw CommandRejected('stale');
      rows.add(found.single);
    }
    final id = await CommandJournal(s).record('discardOverride', cardId: cardId, expectedRevision: cards.single['revision'] as int,
        args: {'overrideIds': rows.map((o) => o.row['id']).toList()});
    for (final o in rows) { await CommandJournal(s).revoke(o.table, o.row['id'] as String, id); }
    await rebuildProjection(s, cardId);
    return id;
  });

  List<Map<String, String>> _jsonTargets(List<_Target> targets) => [for (final item in targets) {'eventKey': item.target.eventKey, 'selector': item.target.selector}];

  Future<List<_Target>> _targets(Row card, List<MentionTarget> targets) async {
    final cardId = card['id'] as String, run = card['current_run_id'] as String, revision = card['revision'] as int;
    final events = await s.q('SELECT * FROM events WHERE card_id=? ORDER BY ordinal', [cardId]);
    for (final target in targets.toSet()) { await _event(cardId, target.eventKey, revision, run); }
    final extract = jsonDecode((await s.q("SELECT payload_json FROM run_outputs WHERE run_id=? AND stage='extract'", [run])).single['payload_json'] as String) as Map;
    final time = jsonDecode((await s.q("SELECT payload_json FROM run_outputs WHERE run_id=? AND stage='time'", [run])).single['payload_json'] as String) as Map;
    final effective = await effectiveSegmentation(s, card, extract, time), segs = effective.spans;
    final keys = [for (final e in events) e['event_key'] as String];
    final objects = await rebuildPeople(s, card, cardPersonInputFromExtract(effective.extract), keys, segs, persist: false);
    final selected = <_Target>[];
    for (final target in targets.toSet()) {
      final rows = await s.q('SELECT selectors FROM mentions WHERE event_key=?', [target.eventKey]);
      if (!rows.any((m) => (jsonDecode(m['selectors'] as String) as List).contains(target.selector))) throw CommandRejected('not_found');
      final ordinal = keys.indexOf(target.eventKey);
      final matches = objects.where((m) => m.segment == ordinal && m.selector == target.selector).toList();
      if (matches.length != 1 || !matches.single.exists) throw CommandRejected('not_found');
      final object = matches.single;
      final start = object.spans.isEmpty ? null : object.spans.keys.reduce((a, b) => a < b ? a : b);
      // 待定（沿用 E2a）：人工补人没有原文位置时，C7 沿用事件范围作为证据锚点，不生成整段人名下划线。
      final anchor = start == null ? TextAnchor.at(card['content'] as String, segs[ordinal].$1, segs[ordinal].$2)
          : TextAnchor.at(card['content'] as String, segs[ordinal].$1 + start, segs[ordinal].$1 + object.spans[start]!);
      selected.add((target: target, anchor: anchor, object: object));
    }
    return selected;
  }

  Future<List<Row>> _matchingRows(String cardId, MentionTarget target) async {
    final events = await s.q('SELECT event_key, span_start, span_end FROM events WHERE card_id=? ORDER BY ordinal', [cardId]);
    final keys = [for (final e in events) e['event_key'] as String], ordinal = events.indexWhere((e) => e['event_key'] == target.eventKey);
    final segments = [for (final e in events) (e['span_start'] as int, e['span_end'] as int)];
    return [for (final row in await s.q("SELECT * FROM card_person_overrides WHERE card_id=? AND target_kind='mention' AND target_signature=? AND revoked_utc_ms IS NULL ORDER BY created_utc_ms,id", [cardId, target.selector]))
      if (mentionOverrideSegment(row, keys, segments) == ordinal || (mentionOverrideSegment(row, keys, segments) == null && row['event_key'] == target.eventKey)) row];
  }

  Future<({List<_Target> targets, List<Row> cleared, List<({String table, Row row})> effects})> _resetPlan(Row card, List<MentionTarget> targets) async {
    final selected = await _targets(card, targets), cleared = <String, Row>{};
    for (final item in selected) {
      for (final row in await _matchingRows(card['id'] as String, item.target)) { cleared[row['id'] as String] = row; }
      if (item.target.selector.startsWith('add:')) {
        final added = await s.q("SELECT * FROM card_person_overrides WHERE id=? AND card_id=? AND target_kind='mention_add' AND revoked_utc_ms IS NULL", [item.target.selector.substring(4), card['id']]);
        for (final row in added) { cleared[row['id'] as String] = row; }
      }
    }
    final origins = {for (final o in cleared.values) if (o['origin_command_id'] != null) o['origin_command_id'] as String};
    final effects = <({String table, Row row})>[];
    if (origins.isNotEmpty) {
      final params = List.filled(origins.length, '?').join(',');
      for (final table in ['person_aliases', 'rejection_rules', 'user_relations']) {
        final active = table == 'user_relations' ? "state='active'" : 'revoked_utc_ms IS NULL';
        for (final row in await s.q('SELECT * FROM $table WHERE origin_command_id IN ($params) AND $active ORDER BY ${commandRowKey(table)}', origins.toList())) { effects.add((table: table, row: row)); }
      }
    }
    return (targets: selected, cleared: cleared.values.toList(), effects: effects);
  }

  String _person(PersonSignatures signatures, String id) {
    try { return signatures.finalPerson(id); } on StateError { throw CommandRejected('no_person'); }
  }
  Future<Row> _currentCard(String id) async {
    final rows = await s.q('SELECT * FROM cards WHERE id=?', [id]);
    if (rows.isEmpty) throw CommandRejected('not_found');
    final card = rows.single;
    if (card['deleted_utc_ms'] != null || card['current_run_id'] == null || card['projection_revision'] != card['revision']) throw CommandRejected('stale');
    return card;
  }
  Future<Row> _card(String id, int revision, String run) async {
    final card = await _currentCard(id);
    if (card['revision'] != revision || card['current_run_id'] != run) throw CommandRejected('stale');
    return card;
  }
  Future<Row> _event(String cardId, String key, int revision, String run) async {
    final rows = await s.q('SELECT * FROM events WHERE event_key=? AND card_id=?', [key, cardId]);
    if (rows.isEmpty) throw CommandRejected('not_found');
    final event = rows.single;
    if (event['source_revision'] != revision || event['source_run_id'] != run) throw CommandRejected('stale');
    return event;
  }
  Future<void> _insert(String command, String card, MentionTarget target, int revision, String kind, TextAnchor anchor, String operation, Map fields) =>
      insertPersonOverride(s, command, cardId: card, baseRevision: revision, kind: kind, eventKey: target.eventKey, signature: target.selector,
          anchor: anchor, operation: operation, value: fields);
}
