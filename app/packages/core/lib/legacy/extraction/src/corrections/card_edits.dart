import '../ai/card_edit_planner.dart';
import '../../../../base/src/text/spans.dart';
import '../domain/event_time_value.dart';
import '../../../../base/src/logical_day.dart';
import '../../../../infra/src/db/store.dart';
import '../../../../infra/src/commands/command_log.dart';

export '../ai/card_edit_planner.dart' show CardEditPlanner, CardEditOutcome;

class CardEditContext {
  CardEditContext({
    required this.cardId,
    required this.revision,
    required this.runId,
    required this.content,
    required this.inputTime,
    required this.events,
    required this.people,
    required this.threads,
  });
  final String cardId, runId, content, inputTime;
  final int revision;
  // 后端 key/id 只留在本地上下文；toJson 显式挑选模型可见字段。
  final List<Row> events, people, threads;
  Map<String, Object?> toJson() => {
    'content': content,
    'input_time': inputTime,
    'events': [
      for (final e in events)
        {
          for (final k in [
            'ref',
            'text',
            'summary',
            'tense',
            'time',
            'mentions',
            'threads',
          ])
            k: e[k],
        },
    ],
    'people': [
      for (final p in people)
        {
          for (final k in ['ref', 'name', 'descriptor', 'confirmed']) k: p[k],
        },
    ],
    'threads': [
      for (final t in threads) {'ref': t['ref'], 'title': t['title']},
    ],
  };
}

class CardEditOp {
  CardEditOp(this.op, this.eventKey, Map<String, Object?> fields)
    : fields = Map.unmodifiable({
        for (final e in fields.entries)
          e.key: e.value is List
              ? List<String>.unmodifiable((e.value as List).cast<String>())
              : e.value,
      });
  final String op, eventKey;
  final Map<String, Object?> fields;
  Set<String> get targets => {
    eventKey,
    ...?fields['eventKeys'] as List<String>?,
  };
  bool get structural => op == 'split' || op == 'merge';
}

class CardEditProposal {
  CardEditProposal({
    required this.cardId,
    required this.expectedRevision,
    required this.expectedRunId,
    required List<CardEditOp> ops,
    required List<String> lines,
    required this.reply,
    required List<String> problems,
  }) : ops = List.unmodifiable(ops),
       lines = List.unmodifiable(lines),
       problems = List.unmodifiable(problems);
  final String cardId, expectedRunId, reply;
  final int expectedRevision;
  final List<CardEditOp> ops;
  final List<String> lines, problems;
}

Future<CardEditContext> readCardEditContext(Store s, String cardId) => s.tx(
  () async {
    final rows = await s.q(
      'SELECT * FROM cards WHERE id=? AND deleted_utc_ms IS NULL',
      [cardId],
    );
    if (rows.isEmpty) throw CommandRejected('stale');
    final card = rows.single;
    if (card['current_run_id'] == null ||
        card['projection_revision'] != card['revision']) {
      throw CommandRejected('stale');
    }
    final events = (await s.q(
      'SELECT * FROM events WHERE card_id=? AND source_revision=? AND source_run_id=? ORDER BY span_start,event_key',
      [cardId, card['revision'], card['current_run_id']],
    )).map((e) => <String, Object?>{...e}).toList();
    final people = <Row>[], refs = <String, String>{};
    final mentions = await s.q(
      'SELECT m.id,m.evidence_key AS event_key,m.person_id,m.pending_key AS pending_person_key,m.role,m.surface,m.descriptor,m.source,m.selectors,'
      'p.display_name,p.archived_utc_ms,p.merged_into FROM card_people m JOIN events e ON e.event_key=m.evidence_key '
      'LEFT JOIN people p ON p.id=m.person_id WHERE e.card_id=? ORDER BY e.ordinal,m.id',
      [cardId],
    );
    for (final mention in mentions) {
      final id =
          mention['person_id'] as String? ??
          mention['pending_person_key'] as String;
      if (refs.containsKey(id) || people.length >= 150) continue;
      final ref = 'P${people.length + 1}';
      refs[id] = ref;
      people.add({
        'ref': ref,
        'personId': mention['person_id'],
        'pendingKey': mention['pending_person_key'],
        'name': mention['display_name'] ?? mention['surface'],
        'descriptor': mention['descriptor'],
        'confirmed': mention['person_id'] != null,
      });
    }
    for (final person in await s.q(
      'SELECT id,display_name FROM people WHERE is_self=0 AND confirmed_utc_ms IS NOT NULL AND archived_utc_ms IS NULL AND merged_into IS NULL ORDER BY confirmed_utc_ms,id',
    )) {
      final id = person['id'] as String;
      if (refs.containsKey(id) || people.length >= 150) continue;
      final ref = 'P${people.length + 1}';
      refs[id] = ref;
      people.add({
        'ref': ref,
        'personId': id,
        'pendingKey': null,
        'name': person['display_name'],
        'descriptor': '',
        'confirmed': true,
      });
    }
    final threads = [
      for (final t in await s.q(
        'SELECT t.id,t.title FROM threads t WHERE t.archived_utc_ms IS NULL '
        "ORDER BY EXISTS(SELECT 1 FROM thread_event_links l JOIN events e ON e.event_key=l.event_key WHERE l.thread_id=t.id AND e.card_id=? AND l.state='linked') DESC,t.created_utc_ms,t.id LIMIT 100",
        [cardId],
      ))
        {...t},
    ];
    final threadRefs = <String, String>{};
    for (var i = 0; i < threads.length; i++) {
      threads[i]['ref'] = 'T${i + 1}';
      threadRefs[threads[i]['id'] as String] = 'T${i + 1}';
    }
    for (var i = 0; i < events.length; i++) {
      final event = events[i], key = event['event_key'] as String;
      final times = await s.q(
        "SELECT surface FROM temporal_mentions WHERE event_key=? AND target='event' AND role<>'deadline' ORDER BY span_start",
        [key],
      );
      event.addAll({
        'ref': 'E${i + 1}',
        'text': (card['content'] as String).substring(
          event['span_start'] as int,
          event['span_end'] as int,
        ),
        'time': _timeDescription(event, times, card['input_tz'] as String),
        'mentions': [
          for (final m in mentions.where((m) => m['event_key'] == key))
            if (refs[m['person_id'] ?? m['pending_person_key']]
                case final String ref)
              {'person': ref, 'role': m['role']},
        ],
        'threads': [
          for (final l in await s.q(
            "SELECT thread_id FROM thread_event_links WHERE event_key=? AND state='linked'",
            [key],
          ))
            if (threadRefs[l['thread_id']] != null) threadRefs[l['thread_id']],
        ],
      });
    }
    final wall = utcMsToWall(
      card['input_tz'] as String,
      card['input_utc_ms'] as int,
    );
    final offset = card['input_offset_min'] as int;
    final offsetText = '${offset < 0 ? '-' : '+'}${(offset.abs() ~/ 60).toString().padLeft(2,'0')}:${(offset.abs() % 60).toString().padLeft(2,'0')}';
    return CardEditContext(
      cardId: cardId,
      revision: card['revision'] as int,
      runId: card['current_run_id'] as String,
      content: card['content'] as String,
      inputTime: '${wall.toIso8601String().substring(0,19)}$offsetText (${card['input_tz']})',
      events: events,
      people: people,
      threads: threads,
    );
  },
);

String _timeDescription(Row event, List<Row> expressions, String tz) {
  final raw = expressions.map((t) => t['surface']).join('、');
  if (event['occurs_status'] == 'resolved' &&
      event['occurs_start_utc_ms'] is int) {
    final start = utcMsToWall(tz, event['occurs_start_utc_ms'] as int);
    String date(DateTime t) => '${t.year}年${t.month}月${t.day}日';
    String hm(DateTime t) =>
        '${t.hour.toString().padLeft(2, '0')}:${t.minute.toString().padLeft(2, '0')}';
    final precision = event['occurs_precision'];
    var label = precision == 'year'
        ? '${start.year}年'
        : precision == 'month'
        ? '${start.year}年${start.month}月'
        : precision == 'week'
        ? '${date(start)}起的一周'
        : date(start);
    if (const {'hour', 'minute', 'part_of_day'}.contains(precision)) {
      label += ' ${hm(start)}';
      if (event['occurs_end_utc_ms'] is int) {
        final end = utcMsToWall(tz, event['occurs_end_utc_ms'] as int);
        label += '至${dayOf(end) == dayOf(start) ? '' : date(end)}${hm(end)}';
      }
    }
    return '${raw.isEmpty ? '' : '$raw：'}$label${event['occurs_source'] == 'user' ? '（用户指定）' : ''}';
  }
  if (event['occurs_status'] == 'ambiguous') {
    return '${raw.isEmpty ? '发生时间' : raw}（有歧义，尚未确定）';
  }
  return raw.isEmpty ? '无明确发生时间（按记录时间）' : '$raw（未解析为确定时间）';
}

Future<CardEditProposal> proposeCardEdit(
  Store s,
  CardEditPlanner planner,
  String cardId,
  String instruction,
) async {
  CardEditContext ctx;
  try {
    ctx = await readCardEditContext(s, cardId);
  } catch (_) {
    return CardEditProposal(
      cardId: cardId,
      expectedRevision: 0,
      expectedRunId: '',
      ops: [],
      lines: [],
      reply: '',
      problems: ['记录尚未识别完成或已经改变，请稍后重试。'],
    );
  }
  CardEditProposal empty(String problem) => CardEditProposal(
    cardId: cardId,
    expectedRevision: ctx.revision,
    expectedRunId: ctx.runId,
    ops: [],
    lines: [],
    reply: '',
    problems: [problem],
  );
  if (instruction.trim().isEmpty) return empty('请输入想修改的内容。');
  CardEditOutcome outcome;
  try {
    outcome = await planner.plan(ctx, instruction);
  } catch (_) {
    return empty('识别服务暂时不可用，请稍后再试。');
  }
  if (outcome.problem != null) return empty(outcome.problem!);
  final raw = outcome.raw;
  if (raw is! Map || raw['ops'] is! List || raw['reply'] is! String) {
    return empty('模型返回的修改方案不合规，请换一句话再试。');
  }
  final ops = <CardEditOp>[], lines = <String>[], problems = <String>[];
  final eventRefs = {for (final e in ctx.events) e['ref']: e},
      peopleRefs = {for (final p in ctx.people) p['ref']: p},
      threadRefs = {for (final t in ctx.threads) t['ref']: t};
  for (var index = 0; index < (raw['ops'] as List).length; index++) {
    final item = (raw['ops'] as List)[index];
    try {
      if (item is! Map || item['op'] is! String) {
        throw const FormatException('操作格式不正确');
      }
      final op = item['op'] as String;
      final selected = op == 'merge' ? item['events'] : [item['event']];
      if (selected is! List ||
          selected.isEmpty ||
          selected.any((ref) => !eventRefs.containsKey(ref))) {
        throw const FormatException('事件编号不存在');
      }
      final events = selected.map((ref) => eventRefs[ref]!).toList(),
          event = events.first,
          key = event['event_key'] as String;
      final title = event['summary'] as String? ?? event['text'] as String;
      final fields = <String, Object?>{};
      String line;
      String string(String name) {
        final value = item[name];
        if (value is! String || value.trim().isEmpty) {
          throw FormatException('$name 不能为空');
        }
        return value.trim();
      }

      switch (op) {
        case 'split':
          final fragments = item['fragments'];
          if (fragments is! List ||
              fragments.length < 2 ||
              fragments.any((f) => f is! String || f.isEmpty) ||
              fragments.join() != event['text']) {
            throw const FormatException('拆分片段必须逐字拼回原事件原文');
          }
          var offset = event['span_start'] as int;
          final boundaries = graphemeBoundaries(ctx.content);
          for (final fragment in fragments.take(fragments.length - 1)) {
            offset += (fragment as String).length;
            if (!boundaries.contains(offset) ||
                !RegExp(r'[，,、；;：:。！？!?…\r\n]')
                    .hasMatch(ctx.content.substring(offset - 1, offset))) {
              throw const FormatException('只能在分句标点后拆分');
            }
          }
          fields['fragments'] = fragments.cast<String>();
          line =
              '拆成${fragments.length}件：${fragments.map((f) => '「$f」').join('｜')}';
        case 'merge':
          if (events.length != 2 ||
              events[0]['span_end'] != events[1]['span_start']) {
            throw const FormatException('只能合并相邻的前后两件事');
          }
          fields['eventKeys'] = events
              .map((e) => e['event_key'] as String)
              .toList();
          line = '合并「$title」和「${events.last['summary']}」';
        case 'summary':
          fields['summary'] = string('text');
          line = '「$title」摘要改为「${fields['summary']}」';
        case 'tense':
          final tense = string('tense');
          if (!const {'past', 'ongoing', 'planned'}.contains(tense)) {
            throw const FormatException('时态不正确');
          }
          fields['tense'] = tense;
          line =
              '「$title」改成${{'past': '已经发生', 'ongoing': '正在进行', 'planned': '计划'}[tense]}';
        case 'time':
          final start = item['start_min'], end = item['end_min'];
          if ((start != null && start is! int) ||
              (end != null && end is! int)) {
            throw const FormatException('时间分钟必须是整数');
          }
          final value = eventTimeValue((
            date: string('date'),
            precision: string('precision'),
            startMin: start as int?,
            endMin: end as int?,
          ));
          if (value == null) throw const FormatException('日期、精度或时间区间不正确');
          fields.addAll(value);
          final precision = {'day':'整天','week':'周','month':'月','year':'年','part_of_day':'时段','hour':'小时','minute':'分钟'}[value['precision']];
          final startMinute = value['start_min'] as int?, endMinute = value['end_min'] as int?;
          String at(int minute) => DateTime.parse('${value['date']}T00:00:00Z').add(Duration(minutes: minute))
            .toIso8601String().substring(0,16).replaceAll('T',' ');
          final when = startMinute == null ? '${value['date']}' : '${at(startMinute)} 至 ${at(endMinute!)}';
          line = '「$title」发生时间改为 $when（$precision）';
        case 'mention_role':
        case 'mention_remove':
        case 'mention_add':
          final person = peopleRefs[item['person']];
          if (person == null) throw const FormatException('人物编号不存在');
          fields['personId'] = person['personId'];
          fields['pendingKey'] = person['pendingKey'];
          if (op == 'mention_add' && person['personId'] == null) {
            throw const FormatException('请先确认这个人物，再补入事件');
          }
          if (op != 'mention_add' &&
              !(event['mentions'] as List).any(
                (m) => (m as Map)['person'] == person['ref'],
              )) {
            throw const FormatException('该事件中没有这个人物');
          }
          if (op != 'mention_remove') {
            final role = string('role');
            if (!const {'participant', 'mentioned'}.contains(role)) {
              throw const FormatException('人物角色不正确');
            }
            fields['role'] = role;
          }
          line = op == 'mention_remove'
              ? '「$title」里去掉${person['name']}'
              : op == 'mention_add'
              ? '「$title」里补入${person['name']}'
              : '「$title」中${person['name']}改为${fields['role'] == 'participant' ? '参与' : '提及'}';
        case 'link_thread':
          final thread = threadRefs[item['thread']];
          if (thread == null) throw const FormatException('事件线编号不存在');
          fields['threadId'] = thread['id'];
          line = '「$title」归到事件线「${thread['title']}」';
        case 'unlink_thread':
          final current = (event['threads'] as List);
          if (current.isEmpty) throw const FormatException('该事件当前没有归属的事件线');
          fields['threadId'] = threadRefs[current.single]!['id'];
          line = '「$title」移出事件线「${threadRefs[current.single]!['title']}」';
        case 'create_thread':
          fields['title'] = string('title');
          line = '新建事件线「${fields['title']}」，把「$title」归进去';
        default:
          throw const FormatException('不支持的修改操作');
      }
      ops.add(CardEditOp(op, key, fields));
      lines.add(line);
    } catch (e) {
      problems.add(
        '第${index + 1}项未采用：${e is FormatException ? e.message : '操作字段格式不正确'}。',
      );
    }
  }
  final rejected = <int>{};
  for (var i = 0; i < ops.length; i++) {
    for (var j = i + 1; j < ops.length; j++) {
      if ((ops[i].structural || ops[j].structural) &&
          ops[i].targets.intersection(ops[j].targets).isNotEmpty) {
        rejected.add(i);
        rejected.add(j);
      }
    }
  }
  if (rejected.isNotEmpty) problems.add('同一事件的拆分或合并与其它修改冲突，相关操作均未采用；请分两次修改。');
  return CardEditProposal(
    cardId: cardId,
    expectedRevision: ctx.revision,
    expectedRunId: ctx.runId,
    ops: [
      for (var i = 0; i < ops.length; i++)
        if (!rejected.contains(i)) ops[i],
    ],
    lines: [
      for (var i = 0; i < lines.length; i++)
        if (!rejected.contains(i)) lines[i],
    ],
    reply: raw['reply'] as String,
    problems: problems,
  );
}
