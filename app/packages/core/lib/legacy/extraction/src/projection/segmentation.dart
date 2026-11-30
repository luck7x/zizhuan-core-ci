// 人工分段的只读适配：原 extract/time 检查点保持不变，所有投影消费同一份有效段。
import 'dart:convert';

import 'package:characters/characters.dart';

import '../../../../base/src/text/spans.dart';
import '../../../../base/src/logical_day.dart';
import '../../../../base/src/time_rules.dart';
import '../../../../infra/src/db/store.dart';

String segmentSummary(String text) => text.replaceAll(
  RegExp(r'^[\s\p{P}\p{S}]+|[\s\p{P}\p{S}]+$', unicode: true), '',
).characters.take(20).join();

class EffectiveSegmentation {
  EffectiveSegmentation(this.extract, this.time, this.spans, this.keys, [this.reviewRanges = const {}]);
  final Map extract, time;
  final List<(int, int)> spans;
  final List<String>? keys;
  final Set<(String, int, int)> reviewRanges;
}

Future<EffectiveSegmentation> effectiveSegmentation(
  Store s,
  Row card,
  Map extract,
  Map time,
) async {
  final text = card['content'] as String;
  final original = locateSegments(text, [
    for (final seg in extract['segments'] as List)
      (seg as Map)['text'] as String,
  ]);
  if (original == null) throw StateError('当前轮次切分与正文不一致');
  final overrides = await s.q(
    "SELECT * FROM user_overrides WHERE card_id=? AND target_kind='segmentation' AND operation='set' "
    "AND revoked_utc_ms IS NULL AND remap_state IN ('ok','remapped') ORDER BY created_utc_ms DESC,id DESC",
    [card['id']],
  );
  if (overrides.isEmpty) {
    return EffectiveSegmentation(extract, time, original, null);
  }
  final boundaries =
      ((jsonDecode(overrides.first['value_json'] as String)
                  as Map)['boundaries']
              as List)
          .cast<Map>();
  final texts = [for (final b in boundaries) b['anchor_text'] as String];
  final spans = locateSegments(text, texts);
  if (spans == null ||
      boundaries.length != spans.length ||
      {for (final b in boundaries) b['event_key']}.length !=
          spans.length ||
      [
        for (var i = 0; i < spans.length; i++)
          boundaries[i]['anchor_start'] == spans[i].$1 &&
              boundaries[i]['anchor_end'] == spans[i].$2,
      ].contains(false)) {
    throw StateError('人工分段锚点与正文不一致');
  }
  final keys = [for (final b in boundaries) b['event_key'] as String];
  int? destination(int start, int end) {
    final found = [
      for (var i = 0; i < spans.length; i++)
        if (spans[i].$1 <= start && end <= spans[i].$2) i,
    ];
    return found.length == 1 ? found.single : null;
  }

  final oldEvents = {
    for (final e in (extract['events'] as List).cast<Map>())
      e['segment'] as int: e,
  };
  final oldTimes = {
    for (final t in (time['events'] as List).cast<Map>())
      t['segment'] as int: t,
  };
  final events = <Map>[], times = <Map>[];
  final relocatedTimes = List.generate(
    spans.length,
    (_) => <({Map mention, int source})>[],
  );
  final relocatedPeople = List.generate(spans.length, (_) => <Map>[]);
  for (final entry in oldEvents.entries) {
    final oldIndex = entry.key, offset = original[oldIndex].$1;
    for (final m in (entry.value['mentions'] as List).cast<Map>()) {
      final person = (extract['people'] as List).cast<Map>().singleWhere(
        (p) => p['ref'] == m['person'],
      );
      final positions = m['spans'] is List
          ? (m['spans'] as List).cast<List>()
          : [
              for (
                var n = 1;
                locateNth(
                      textsFor(extract, oldIndex),
                      person['surface'] as String,
                      n,
                    ) !=
                    null;
                n++
              )
                [
                  locateNth(
                    textsFor(extract, oldIndex),
                    person['surface'] as String,
                    n,
                  )!.$1,
                  locateNth(
                    textsFor(extract, oldIndex),
                    person['surface'] as String,
                    n,
                  )!.$2,
                ],
            ];
      final grouped = <int, List<List<int>>>{};
      for (final position in positions) {
        final start = offset + (position[0] as int),
            end = offset + (position[1] as int),
            index = destination(start, end);
        if (index != null) {
          (grouped[index] ??= []).add([
            start - spans[index].$1,
            end - spans[index].$1,
          ]);
        }
      }
      for (final group in grouped.entries) {
        relocatedPeople[group.key].add({...m, 'spans': group.value});
      }
    }
    for (final mention
        in (oldTimes[oldIndex]!['mentions'] as List).cast<Map>()) {
      final at = mention['at'] as List,
          start = offset + (at[0] as int),
          end = offset + (at[1] as int),
          index = destination(start, end);
      if (index != null) {
        relocatedTimes[index].add((
          mention: {
            ...mention,
            'at': [start - spans[index].$1, end - spans[index].$1],
          },
          source: oldIndex,
        ));
      }
    }
  }
  for (var i = 0; i < spans.length; i++) {
    final source = original.indexWhere(
          (r) => r.$1 <= spans[i].$1 && spans[i].$1 < r.$2,
        ),
        base = oldEvents[source]!;
    final defaultSummary = boundaries[i]['summary'];
    if (spans[i] == original[source] && defaultSummary is! String) {
      // 完全没动的模型段原样复用；不能被前一段的未解析时间、截止时间或人工拆分污染。
      events.add({...base, 'segment': i});
      times.add({...oldTimes[source]!, 'segment': i});
      continue;
    }
    final mentions = relocatedTimes[i];
    final own = mentions
        .where(
          (t) =>
              t.mention['target'] == 'event' && t.mention['role'] != 'deadline',
        )
        .toList();
    Map effective;
    if (own.isEmpty) {
      // 不复制父事件的时间；无本段时间表达时，只承接原文前一段已确定的 AI 时间，不复制时间下划线。
      effective = i > 0
          ? Map.from(times.last)
          : {
              'occurs_start_utc_ms': null,
              'occurs_end_utc_ms': null,
              'occurs_precision': 'unknown',
              'occurs_status': 'none',
              'occurs_source': 'default_input',
              'occurrence_date': card['record_date'],
              'planned_for_date': null,
            };
    } else {
      final sources = own.map((t) => t.source).toSet(), candidates = <Map>[];
      for (final origin in sources) {
        final all = (oldTimes[origin]!['mentions'] as List)
            .cast<Map>()
            .where((t) => t['target'] == 'event' && t['role'] != 'deadline')
            .length;
        if (own.where((t) => t.source == origin).length == all) {
          candidates.add(oldTimes[origin]!); // 原表达式集合完整：保留 S3 已计算的范围/时长组合。
        } else {
          for (final t in own.where((t) => t.source == origin)) {
            candidates.add(
              _timeFromMention(card, t.mention, base['tense'] as String),
            );
          }
        }
      }
      final usable =
          candidates.where((t) => t['occurs_start_utc_ms'] != null).toList()
            ..sort(
              (a, b) =>
                  _precisionOrder(a['occurs_precision'])
                      .compareTo(_precisionOrder(b['occurs_precision'])),
            );
      effective = Map.from(usable.isEmpty ? candidates.first : usable.first);
      if (usable
          .skip(1)
          .any(
            (t) =>
                t['occurs_precision'] == effective['occurs_precision'] &&
                ((t['occurs_start_utc_ms'] as int) >=
                        (effective['occurs_end_utc_ms'] as int) ||
                    (t['occurs_end_utc_ms'] as int) <=
                        (effective['occurs_start_utc_ms'] as int)),
          )) {
        effective['occurs_status'] = 'ambiguous';
      }
    }
    final start = effective['occurs_start_utc_ms'] as int?;
    effective['planned_for_date'] =
        base['tense'] == 'planned' &&
            effective['occurs_status'] == 'resolved' &&
            start != null
        ? utcMsToWall(
            card['input_tz'] as String,
            start,
          ).toIso8601String().substring(0, 10)
        : null;
    times.add({
      ...effective,
      'segment': i,
      'mentions': mentions.map((t) => t.mention).toList(),
    });
    events.add({
      ...base,
      'summary': defaultSummary is String ? defaultSummary
        : spans[i].$1 >= original[source].$1 && spans[i].$2 <= original[source].$2 ? segmentSummary(texts[i]) : base['summary'],
      'segment': i,
      'mentions': relocatedPeople[i],
      'time_mentions': [
        for (final t in mentions)
          {
            'surface': t.mention['surface'],
            'occurrence': _occurrence(
              texts[i],
              t.mention['surface'] as String,
              (t.mention['at'] as List).first as int,
            ),
            'role': t.mention['role'],
            'target': t.mention['target'],
          },
      ],
    });
  }
  final refs = {
    for (final p in (extract['people'] as List).cast<Map>())
      p['ref']: p['surface'] as String,
  };
  int? factDestination(
    Map fact,
    List<String> people, {
    String? title,
    String? ref,
  }) {
    final oldIndex = fact['segment'] as int, offset = original[oldIndex].$1;
    final targeted = {
      for (var i = 0; i < relocatedTimes.length; i++)
        if (relocatedTimes[i].any(
          (t) => t.mention['target'] == ref && t.mention['role'] == 'when',
        ))
          i,
    };
    if (ref != null && targeted.length == 1) return targeted.single;
    Set<int> positions(String value) => {
      for (
        var n = 1;
        locateNth(textsFor(extract, oldIndex), value, n) != null;
        n++
      )
        if (destination(
              offset + locateNth(textsFor(extract, oldIndex), value, n)!.$1,
              offset + locateNth(textsFor(extract, oldIndex), value, n)!.$2,
            )
            case final int index)
          index,
    };
    if (title != null) {
      final found = positions(title);
      if (found.length == 1) return found.single;
    }
    Set<int>? common;
    for (final person in people) {
      final found = positions(refs[person]!);
      common = common == null ? found : common.intersection(found);
    }
    return common?.length == 1
        ? common!.single
        : null; // 无唯一原文位置时跳过，绝不整件复制到多个段。
  }

  final milestones = <Map>[], relations = <Map>[];
  final reviewRanges = <(String, int, int)>{};
  for (final fact in (extract['milestones'] as List).cast<Map>()) {
    final index = factDestination(
      fact,
      (fact['persons'] as List).cast<String>(),
      title: fact['title'] as String,
      ref: fact['ref'] as String,
    );
    if (index != null) {
      milestones.add({...fact, 'segment': index});
    } else {
      final range = original[fact['segment'] as int];
      reviewRanges.add(('milestone', range.$1, range.$2));
    }
  }
  for (final fact in (extract['relations'] as List).cast<Map>()) {
    final index = factDestination(fact, [
      fact['a'] as String,
      fact['b'] as String,
    ]);
    if (index != null) {
      relations.add({...fact, 'segment': index});
    } else {
      final range = original[fact['segment'] as int];
      reviewRanges.add(('relation', range.$1, range.$2));
    }
  }
  return EffectiveSegmentation(
    {
      ...extract,
      'segments': [
        for (final t in texts) {'text': t},
      ],
      'events': events,
      'milestones': milestones,
      'relations': relations,
    },
    {...time, 'events': times},
    spans,
    keys,
    reviewRanges,
  );
}

String textsFor(Map extract, int index) =>
    ((extract['segments'] as List)[index] as Map)['text'] as String;
int _occurrence(String text, String surface, int at) {
  for (var n = 1; ; n++) {
    final found = locateNth(text, surface, n);
    if (found == null || found.$1 == at) return n;
  }
}

int _precisionOrder(Object? p) => const [
  'minute',
  'hour',
  'part_of_day',
  'day',
  'week',
  'month',
  'year',
  'unknown',
].indexOf(p as String);
Map _timeFromMention(Row card, Map mention, String tense) {
  final start = mention['start_utc_ms'] as int?,
      end = mention['end_utc_ms'] as int?,
      precision = mention['precision'] as String?;
  final tz = card['input_tz'] as String;
  final ctx = TimeContext(
    utcMsToWall(tz, card['input_utc_ms'] as int),
    tzName: tz,
    boundaryMin: card['day_boundary_min'] as int,
    tense: Tense.values.byName(tense),
  );
  final usable = start != null && end != null && precision != null;
  final result = usable
      ? TimeResult(
          Status.values.byName(mention['status'] as String),
          [Span(utcMsToWall(tz, start), utcMsToWall(tz, end))],
          precision: precision == 'part_of_day'
              ? Precision.partOfDay
              : Precision.values.byName(precision),
        )
      : null;
  return {
    'occurs_start_utc_ms': start,
    'occurs_end_utc_ms': end,
    'occurs_precision': precision ?? 'unknown',
    'occurs_status': mention['status'],
    'occurs_source': usable ? 'rule' : 'default_input',
    'occurrence_date':
        (result == null ? ctx.recordDate : occurrenceDate(result, ctx))
            ?.toIso8601String()
            .substring(0, 10),
    'planned_for_date': null,
  };
}
