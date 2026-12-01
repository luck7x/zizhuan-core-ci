// 第 5 步对拍第三层（docs/extraction-retire-plan.md §5.5）：同样的库，一个继续用逐卡识别，一个转换后改用来源表；
// 同样的操作逐步比较人物结果、待确认、纠正、别名、拒绝规则、人物与关系。另有一组随机场景。全部虚构；删旧识别时一起删。
import 'dart:convert';
import 'dart:math';

import 'package:drift/native.dart';
import 'package:test/test.dart';
import 'package:timezone/data/latest.dart' as tzdata;
import 'package:zizhuan_core/assembly/assembly.dart';
import 'package:zizhuan_core/base/src/clock.dart';
import 'package:zizhuan_core/base/src/ids.dart';
import 'package:zizhuan_core/infra/src/commands/command_log.dart';
import 'package:zizhuan_core/infra/src/db/database.dart';
import 'package:zizhuan_core/infra/src/db/store.dart';
import 'package:zizhuan_core/legacy/extraction/src/ai/extract_v3_assets.dart';
import 'package:zizhuan_core/legacy/extraction/src/corrections/affected_cards.dart';
import 'package:zizhuan_core/legacy/extraction/src/corrections/corrections.dart';
import 'package:zizhuan_core/legacy/extraction/src/corrections/undo.dart';
import 'package:zizhuan_core/legacy/extraction/src/pipeline/runner.dart';
import 'package:zizhuan_core/legacy/extraction/src/projection/card_people_host.dart';
import 'package:zizhuan_core/legacy/extraction/src/projection/rebuild.dart';
import 'package:zizhuan_core/people/src/card_people_host.dart';
import 'package:zizhuan_core/people/src/card_people_source_host.dart';
import 'package:zizhuan_core/people/src/commands/people.dart';
import 'package:zizhuan_core/people/src/commands/person_corrections.dart';
import 'package:zizhuan_core/people/src/db/card_people_source_migration.dart';
import 'package:zizhuan_core/people/src/domain/identity.dart';

import '../legacy/extraction/pipeline_test.dart' show FakeExtractor;
import '../support/convert_check.dart';
import '../support/convert_samples.dart';

Map ref(String id, String surface, [String descriptor = '']) => {'ref': id, 'surface': surface, 'descriptor': descriptor};
Map at(String ref, [String role = 'mentioned']) => {'person': ref, 'role': role};

/// 一份抽取输出：各段原文、人、每段的提及。
Map output(List<String> segments, List<Map> people, List<List<Map>> mentions,
        {List<Map> milestones = const [], List<Map> relations = const [], Map<int, List<Map>> times = const {}}) =>
    {
      'segments': [for (final t in segments) {'text': t}],
      'people': people,
      'milestones': milestones,
      'relations': relations,
      'events': [
        for (final (i, m) in mentions.indexed)
          {'segment': i, 'summary': '事件$i', 'tense': 'past', 'self_project_hint': 'none', 'mentions': m, 'time_mentions': times[i] ?? []},
      ],
    };

class World {
  World({required this.convert});

  /// true = 转换后改用来源表。
  final bool convert;
  final AppDb db = assembledDb(NativeDatabase.memory());
  final clock = FakeClock(DateTime.utc(2026, 11, 30, 4).millisecondsSinceEpoch);
  late Store s = assembledStore(db, clock, newId: sequentialIds('n'));
  late final _fx = FakeExtractor();
  CardPeopleHost host = const ExtractionCardPeopleHost();
  final cards = <String>[];

  Future<void> publish(Map raw) async {
    final text = [for (final x in raw['segments'] as List) (x as Map)['text']].join();
    cards.add(await cardCommands(s).writeCard(text));
    _fx.script.add((_) => (error: null, raw: raw));
    expect(await Runner(s, _fx, extractV3Schema).runNext(), RunResult.done);
  }

  /// 改成旧格式：提及没有位置。[extra] 加一条在那一段里找不到的提及（段, ref）。
  Future<void> dropSpans(int card, {(int, String)? extra}) async {
    final run = (await s.q('SELECT current_run_id FROM cards WHERE id=?', [cards[card]])).single['current_run_id'];
    final row = (await s.q("SELECT payload_json FROM run_outputs WHERE run_id=? AND stage='extract'", [run])).single;
    final o = jsonDecode(row['payload_json'] as String) as Map;
    for (final e in (o['events'] as List).cast<Map>()) {
      for (final m in (e['mentions'] as List).cast<Map>()) {
        m.remove('spans');
      }
      if (extra != null && e['segment'] == extra.$1) (e['mentions'] as List).insert(0, at(extra.$2));
    }
    await s.x("UPDATE run_outputs SET payload_json=? WHERE run_id=? AND stage='extract'", [jsonEncode(o), run]);
    await s.tx(() => rebuildProjection(s, cards[card]));
  }

  Future<List<Row>> segments(int card) => s.q('SELECT event_key, span_start, span_end FROM events WHERE card_id=? ORDER BY ordinal', [cards[card]]);
  Future<String> split(int card, int segment, int at) async =>
      act(() async => CorrectionCommands(s).splitEvent(cards[card], (await segments(card))[segment]['event_key'] as String, at));
  Future<String> join(int card, int segment) async =>
      act(() async => CorrectionCommands(s).mergeWithNext(cards[card], (await segments(card))[segment]['event_key'] as String));

  /// 转换（只在新库做），并让旧的整卡重建失效：轮次的版本对不上时它直接返回，
  /// 之后（含还在旧代码里的撤销）的人物结果只能来自新代码，漏掉的不会被旧重建补上。之后的 id 换前缀：两边生成的个数不同，比较时换成出现顺序。补零，让按 id 排序等于按创建顺序排序。
  Future<void> upgrade() async {
    if (convert) {
      await s.tx(() async => writeConverted(s, await convertCardPeople(s)));
      await s.x('UPDATE analysis_runs SET card_revision=-1');
      // v15 也要清空（extraction-retire-plan §5.4）：没有代码再重建它们，留着会一直引用人物，撤销"确认新人物"时收不掉这个人
      for (final table in const ['milestones', 'relations', 'candidate_relations']) {
        await s.x('DELETE FROM $table');
      }
      host = const SourceCardPeopleHost();
    }
    var n = 0;
    s = assembledStore(db, clock, newId: () => 'x${(++n).toString().padLeft(6, '0')}');
  }

  Future<String> act(Future<Object?> Function() body) async {
    clock.advance(const Duration(minutes: 1));
    try {
      final result = await body();
      return result is List ? '$result' : 'ok'; // 命令返回的 id 两边不同，只比较恢复预览的内容
    } on CommandRejected catch (e) {
      return '拒绝：${e.reason}';
    }
  }

  Future<String?> personId(String name) async =>
      (await s.q('SELECT id FROM people WHERE display_name=? AND merged_into IS NULL AND archived_utc_ms IS NULL ORDER BY id LIMIT 1', [name])).firstOrNull?['id'] as String?;
  Future<String> need(String name) async => await personId(name) ?? (throw CommandRejected('测试里没有这个人'));

  /// 这张卡上全部（或某一段）里这个人的定位目标：已确认的按人物，没确认的按称呼。
  Future<List<MentionTarget>> targets(int card, String name, [int? segment]) async {
    final id = await personId(name), alias = 'alias:${normalizePersonText(name)}';
    return [
      for (final r in await s.q('SELECT * FROM card_people WHERE card_id=? ORDER BY segment, rowid', [cards[card]]))
        if (segment == null || r['segment'] == segment)
          if (id == null ? (jsonDecode(r['selectors'] as String) as List).contains(alias) : r['person_id'] == id)
            for (final x in (jsonDecode(r['selectors'] as String) as List).cast<String>()) (eventKey: r['evidence_key'] as String, selector: x),
    ];
  }

  Future<(int, String)> guard(int card) async {
    final c = (await s.q('SELECT revision, current_run_id FROM cards WHERE id=?', [cards[card]])).single;
    return (c['revision'] as int, c['current_run_id'] as String? ?? '');
  }

  PersonCorrectionCommands get fix => PersonCorrectionCommands(s, host: host);

  Future<String> confirm(int card, String alias, Future<PersonChoice> Function() choice) => act(() async {
        final p = [
          for (final r in await s.q("SELECT * FROM pending_confirmations WHERE card_id=? AND state='open' ORDER BY rowid", [cards[card]]))
            if ((jsonDecode(r['payload_json'] as String) as Map)['alias'] == alias) r,
        ];
        if (p.isEmpty) throw CommandRejected('测试里没有这条待确认');
        return (await PeopleCommands(s, host: host).confirmPerson(p.first['id'] as String, await choice(), generation: p.first['generation'] as int)).commandId;
      });
  Future<String> confirmNew(int card, String alias) => confirm(card, alias, () async => const NewPerson());
  Future<String> confirmAs(int card, String alias, String name) => confirm(card, alias, () async => ExistingPerson(await need(name)));
  Future<String> notPerson(int card, String alias) => confirm(card, alias, () async => const NotAPerson());

  Future<String> change(int card, String name, {int? segment, String? to, String? role, bool delete = false}) => act(() async {
        final (rev, run) = await guard(card);
        return fix.overrideMention(cards[card], await targets(card, name, segment),
            personId: to == null ? null : await need(to), role: role, delete: delete, expectedRevision: rev, expectedRunId: run);
      });
  Future<String> add(int card, int segment, String name, String role) => act(() async {
        final (rev, run) = await guard(card);
        final keys = await segments(card);
        if (segment >= keys.length) throw CommandRejected('测试里没有这一段');
        return fix.addMention(cards[card], keys[segment]['event_key'] as String, await need(name), role, expectedRevision: rev, expectedRunId: run);
      });

  /// 恢复：先比较预览，再执行。
  Future<String> reset(int card, String name, [int? segment]) async {
    final preview = await act(() async => fix.previewReset(cards[card], await targets(card, name, segment)));
    return '$preview / ${await act(() async {
      final (rev, run) = await guard(card);
      return fix.resetOverrides(cards[card], await targets(card, name, segment), expectedRevision: rev, expectedRunId: run);
    })}';
  }

  /// 合并人物没有命令：直接改行，再重建全部卡（与现有测试相同）。
  Future<String> merge(String from, String into) => act(() async {
        final a = await need(from), b = await need(into);
        if (a == b) throw CommandRejected('同一个人');
        await s.tx(() async {
          await s.x('UPDATE people SET merged_into=? WHERE id=?', [b, a]);
          await _rebuildAll();
        });
        return null;
      });

  /// 撤销倒数第 [back] 条人物命令（连同后来改同一处的）。撤销还在逐卡识别里（E2 才搬走），新库把它的重建换成按来源表重建，
  /// 旧重建不起作用（见 upgrade）。
  Future<String> undo([int back = 0]) => act(() async {
        final rows = await s.q("SELECT id FROM command_log WHERE undone_utc_ms IS NULL AND kind IN "
            "('confirmPerson','overrideMention','addMention','resetOverrides') ORDER BY rowid DESC LIMIT 1 OFFSET ?", [back]);
        if (rows.isEmpty) throw CommandRejected('测试里没有可撤销的命令');
        // 每条命令动过的人工层行：撤销会清掉作废标记，所以先记下
        final touched = <String, List<(String, Row)>>{};
        for (final table in commandOwnedTables) {
          for (final row in await s.q('SELECT * FROM $table')) {
            for (final id in {row['origin_command_id'], row['revoked_by_command_id']}.whereType<String>()) {
              (touched[id] ??= []).add((table, row));
            }
          }
        }
        // 新库：撤销里该重建的那一步（清理新建人物之前）换成按来源表重建，范围与旧代码算出的比较
        Future<void> fromSource(Store s, AffectedCards old) async {
          final args = (await s.q("SELECT args_json FROM command_log WHERE kind='undo' ORDER BY rowid DESC LIMIT 1")).single['args_json'] as String;
          final now = AffectedPeopleCards();
          for (final command in ((jsonDecode(args) as Map)['commandIds'] as List).cast<String>()) {
            final card = (await s.q('SELECT card_id FROM command_log WHERE id=?', [command])).single['card_id'];
            if (card is String) now.cards.add(card);
            for (final (table, row) in touched[command] ?? const <(String, Row)>[]) {
              now.collect(table, row);
            }
          }
          await old.rebuild(s); // 在新库里不会重建，只用它算范围
          await now.rebuild(s);
          // 改过还没识别的、回收站里的两边都不重建，不比
          final current = {
            for (final r in await s.q('SELECT c.id FROM cards c JOIN card_people_state st ON st.card_id=c.id AND st.card_revision=c.revision WHERE c.deleted_utc_ms IS NULL'))
              r['id'] as String,
          };
          expect(now.cards.intersection(current), old.cards.intersection(current), reason: '撤销要重建的卡');
        }

        final undo = host is SourceCardPeopleHost ? UndoCommands(s, rebuild: fromSource) : UndoCommands(s);
        await undo.undo(rows.single['id'] as String, includeLater: true);
        return null;
      });

  Future<void> _rebuildAll() async {
    for (final c in cards) {
      if ((await s.q('SELECT 1 FROM cards WHERE id=? AND deleted_utc_ms IS NULL', [c])).isNotEmpty) await host.cardChanged(s, c);
    }
  }

  Future<List<String>> snapshot() async {
    final labels = <String, String>{};
    return [
      for (final c in cards) ...await peopleResult(s, c),
      for (final t in const ['people', 'person_aliases', 'rejection_rules', 'user_relations'])
        ...[for (final r in await s.q('SELECT * FROM $t ORDER BY rowid')) '$t ${jsonEncode(r)}'],
    ].map((r) => r.replaceAllMapped(RegExp(r'\bx\d{6}\b'), (m) => labels.putIfAbsent(m[0]!, () => '新${labels.length + 1}'))).toList();
  }
}

typedef Step = Future<String> Function(World w);

void main() {
  setUpAll(tzdata.initializeTimeZones);

  /// 两个库做同样的准备和操作，逐步比较。返回每一步的结果（给场景断言"真的做了什么"）。
  Future<List<String>> parity(Future<void> Function(World w) prepare, List<Step> steps, {String name = '', String? sample}) async {
    final old = World(convert: false), now = World(convert: true);
    addTearDown(old.db.close);
    addTearDown(now.db.close);
    // 失败时只列出不同的行
    Future<void> same(String reason) async {
      final a = await old.snapshot(), b = await now.snapshot();
      if ('$a' == '$b') return;
      fail('$name $reason：\n${[
        for (final x in a) if (!b.contains(x)) '旧 $x',
        for (final x in b) if (!a.contains(x)) '新 $x',
      ].join('\n')}${a.toSet().containsAll(b) && b.toSet().containsAll(a) ? '（只有顺序或个数不同）' : ''}');
    }

    for (final w in [old, now]) {
      await prepare(w);
    }
    await same('两个库的准备结果应当相同');
    expect(await checkPeopleConversion(old.s), isPositive, reason: name);
    if (sample != null) await checkSample(old.s, sample); // 固定样本：刚对拍通过、还没转换的旧库
    for (final w in [old, now]) {
      await w.upgrade();
    }
    final results = <String>[];
    for (final (i, step) in steps.indexed) {
      final expected = await step(old);
      expect(await step(now), expected, reason: '$name 第 ${i + 1} 步的结果');
      await same('第 ${i + 1} 步（$expected）之后，此前各步：$results');
      results.add(expected);
    }
    expect(await checkPeopleConversion(old.s), isPositive, reason: '$name 操作之后');
    return results;
  }

  void allDone(List<String> results) => expect(results.where((r) => r.contains('拒绝')), isEmpty, reason: '$results');

  test('单段与多段：同一人在各段角色不同；确认、换人、改角色、删除、补人、恢复、合并与各自的撤销', () async {
    allDone(await parity((w) async {
      await w.publish(output(['早上小张来了。', '晚上和小张、若溪吃饭。'], [ref('p', '小张'), ref('q', '若溪')],
          [[at('p')], [at('p', 'participant'), at('q', 'participant')]]));
      await w.publish(output(['小张的老师打来电话。'], [ref('p', '小张'), ref('q', '老师', '小张的老师')], [[at('p'), at('q')]]));
    }, [
      (w) => w.confirmNew(0, '小张'), // 写了全局别名：第二张卡一起关联
      (w) => w.undo(),
      (w) => w.confirmNew(0, '小张'),
      (w) => w.confirmNew(0, '若溪'),
      (w) => w.change(0, '小张', segment: 0, role: 'participant'),
      (w) => w.undo(),
      (w) => w.change(0, '小张', segment: 1, to: '若溪'), // 同段两个人合成一行
      (w) => w.undo(),
      (w) => w.change(0, '小张', segment: 1, to: '若溪'),
      (w) => w.change(0, '小张', segment: 0, delete: true),
      (w) => w.add(0, 0, '若溪', 'mentioned'),
      (w) => w.change(0, '若溪', segment: 0, role: 'participant'),
      (w) => w.reset(0, '若溪', 0), // 连补的人一起恢复
      (w) => w.undo(),
      (w) => w.reset(0, '若溪', 1),
      (w) => w.notPerson(1, '老师'),
      (w) => w.undo(),
      (w) => w.merge('小张', '若溪'),
      (w) => w.reset(0, '若溪', 1),
      (w) => w.undo(1),
    ], sample: 'roles'));
  });

  test('拆分把同一条提及的两个位置分到两段；大事靠时间目标落段，落不到唯一段的事实丢弃', () async {
    const text = '小张说上午面试，小张妈妈和小张下午也去面试，若溪陪着。';
    allDone(await parity((w) async {
      await w.publish(output([text, '若溪先走了。'], [ref('p', '小张'), ref('m', '小张妈妈'), ref('q', '若溪')], [
        [at('p', 'participant'), at('m')],
        [at('q')],
      ], milestones: [
        // 标题和当事人两段都有，只有时间指明在前一段；漏了提及的若溪只被事实引用
        {'ref': 'm1', 'persons': ['p', 'q'], 'title': '面试', 'segment': 0},
      ], relations: [
        {'a': 'm', 'b': 'q', 'kind': 'friend', 'basis': 'explicit', 'period': 'current', 'segment': 0}, // 拆开后两人不在同一段：丢弃
      ], times: {
        0: [{'surface': '上午', 'occurrence': 1, 'role': 'when', 'target': 'm1'}],
      }));
      expect(await w.confirmNew(0, '小张'), 'ok');
      expect(await w.change(0, '小张', segment: 0, role: 'mentioned'), 'ok');
      expect(await w.split(0, 0, text.indexOf('，') + 1), 'ok');
      expect(await w.split(0, 1, text.indexOf('，若溪') + 1), 'ok');
      final c = (await convertCardPeople(w.s)).cards.single.source;
      expect(c.segments, hasLength(4));
      expect([for (final o in c.occurrences) if (o.ref == 'p' && o.origin == 'mention') o.segment], [0, 1], reason: '同一条提及分到两段');
      expect([for (final o in c.occurrences) if (o.origin == 'fact') (o.ref, o.segment)], [('p', 0), ('q', 0)], reason: '大事按时间目标落在前一段，关系落不到唯一段');
    }, [
      (w) => w.confirmNew(0, '小张妈妈'),
      (w) => w.change(0, '小张', segment: 1, role: 'participant'),
      (w) => w.change(0, '小张妈妈', to: '小张'),
      (w) => w.undo(1),
      (w) => w.reset(0, '小张', 0),
      (w) => w.undo(),
      (w) => w.undo(),
    ], sample: 'split'));
  });

  test('合并两段后升级；同段多种称呼归到同一个人后一起改、一起恢复', () async {
    allDone(await parity((w) async {
      await w.publish(output(['小张来了。', '张哥请客，若溪买单。'], [ref('p', '小张'), ref('z', '张哥'), ref('q', '若溪')],
          [[at('p')], [at('z', 'participant'), at('q')]]));
      expect(await w.confirmNew(0, '小张'), 'ok');
      expect(await w.join(0, 0), 'ok');
      expect((await convertCardPeople(w.s)).cards.single.source.segments, hasLength(1));
    }, [
      (w) => w.confirmAs(0, '张哥', '小张'),
      (w) => w.change(0, '小张', role: 'mentioned'), // 两种称呼一行，一次改两处
      (w) => w.confirmNew(0, '若溪'),
      (w) => w.change(0, '小张', to: '若溪'),
      (w) => w.reset(0, '若溪'),
      (w) => w.undo(),
      (w) => w.undo(2),
    ], sample: 'merge_alias'));
  });

  test('只被大事或关系引用的人：能确认、能标"不是人"，没有提及行', () async {
    allDone(await parity((w) async {
      await w.publish(output(['小张和若溪是同学，阿杰要结婚。'], [ref('p', '小张'), ref('q', '若溪'), ref('j', '阿杰')], [[at('p')]],
          milestones: [{'ref': 'm1', 'persons': ['j'], 'title': '结婚', 'segment': 0}],
          relations: [{'a': 'p', 'b': 'q', 'kind': 'classmate', 'basis': 'explicit', 'period': 'current', 'segment': 0}]));
      expect(await w.s.q('SELECT surface FROM card_people'), [{'surface': '小张'}]);
    }, [
      (w) => w.confirmNew(0, '若溪'),
      (w) => w.notPerson(0, '阿杰'),
      (w) => w.undo(),
      (w) => w.confirmAs(0, '阿杰', '若溪'),
      (w) => w.undo(1),
    ], sample: 'fact_only'));
  });

  test('旧格式没有位置：按称呼找位置（含嵌套称呼）；找不到位置的提及原样保留，拆分后没动的段也一样', () async {
    const first = '小张妈妈叫小张吃饭，小张没去。';
    allDone(await parity((w) async {
      await w.publish(output([first, '若溪来了。'], [ref('p', '小张'), ref('m', '小张妈妈'), ref('q', '若溪')], [
        [at('p', 'participant'), at('m')],
        [at('q')],
      ]));
      await w.dropSpans(0, extra: (1, 'p')); // 第二段里没有小张
      expect(await w.split(0, 0, first.indexOf('，') + 1), 'ok');
      final c = (await convertCardPeople(w.s)).cards.single.source;
      expect([for (final o in c.occurrences) if (o.segment == 2) (o.ref, o.spans.length)], [('p', 0), ('q', 1)]);
    }, [
      (w) => w.confirmNew(0, '小张'),
      (w) => w.change(0, '小张', segment: 1, delete: true),
      (w) => w.notPerson(0, '小张妈妈'),
      (w) => w.undo(),
      (w) => w.reset(0, '小张', 0),
    ], sample: 'old_format'));
  });

  test('改过还没重新识别、在回收站里的卡：结果保持不动，别的卡照常', () async {
    final results = await parity((w) async {
      for (final text in ['小张来了。', '小张走了。', '小张请客。']) {
        await w.publish(output([text], [ref('p', '小张')], [[at('p')]]));
      }
      await cardCommands(w.s).editCard(w.cards[1], '小张后来走了。', expectedRevision: 1);
      await cardCommands(w.s).deleteCard(w.cards[2]);
      final converted = await convertCardPeople(w.s);
      expect(converted.skipped, {w.cards[1]: 'outdated'});
      expect({for (final c in converted.cards) c.cardId}, {w.cards[0], w.cards[2]}, reason: '回收站里的卡也转换，恢复时直接能用');
    }, [
      (w) => w.confirmNew(0, '小张'),
      (w) => w.change(0, '小张', role: 'participant'),
      (w) => w.change(1, '小张', role: 'participant'),
      (w) => w.change(2, '小张', role: 'participant'),
      (w) => w.undo(),
      (w) => w.undo(),
    ], sample: 'outdated');
    expect([for (final r in results) r.contains('拒绝')], [false, false, true, true, false, false]);
  });

  group('随机场景', () {
    const names = ['小张', '张哥', '若溪', '小张妈妈', '老师', '阿杰'], verbs = ['来了', '请客', '说要面试', '上午去跑步', '下午去面试', '没说话'];

    Map randomOutput(Random r) {
      T pick<T>(List<T> list) => list[r.nextInt(list.length)];
      final segments = [
        for (var i = 0; i <= r.nextInt(3); i++)
          '${[for (var k = 0; k <= r.nextInt(3); k++) '${r.nextInt(4) == 0 ? '我' : '${pick(names)}${r.nextInt(3) == 0 ? '和${pick(names)}' : ''}'}${pick(verbs)}'].join('，')}。',
      ];
      final people = [
        for (final (i, n) in names.indexed)
          if (segments.join().contains(n)) ...[ref('p$i', n), if (r.nextInt(4) == 0) ref('d$i', n, '另一个')],
      ]..shuffle(r);
      List<String> inSegment(int i) => [for (final p in people) if (segments[i].contains(p['surface'] as String)) p['ref'] as String];
      final milestones = <Map>[], relations = <Map>[], times = <int, List<Map>>{};
      for (final (i, text) in segments.indexed) {
        final refs = inSegment(i)..shuffle(r);
        if (refs.isNotEmpty && r.nextBool()) {
          milestones.add({'ref': 'm$i', 'persons': refs.take(1 + r.nextInt(2)).toList(), 'title': pick(['面试', '跑步', '请客', '结婚']), 'segment': i});
          if (text.contains('上午') && r.nextBool()) times[i] = [{'surface': '上午', 'occurrence': 1, 'role': 'when', 'target': 'm$i'}];
        }
        if (refs.length > 1 && r.nextBool()) {
          relations.add({'a': refs[0], 'b': refs[1], 'kind': 'friend', 'basis': 'explicit', 'period': 'current', 'segment': i});
        }
      }
      return output(segments, people, [
        for (var i = 0; i < segments.length; i++)
          [for (final p in inSegment(i)..shuffle(r)) if (r.nextInt(5) > 0) at(p, pick(['participant', 'mentioned']))],
      ], milestones: milestones, relations: relations, times: times);
    }

    /// 一步随机操作。参数只取决于随机数，两个库得到的相同。
    Step randomStep(int seed, {required int cards}) => (w) async {
          final r = Random(seed);
          final card = r.nextInt(cards), name = names[r.nextInt(names.length)], other = names[r.nextInt(names.length)];
          final segment = r.nextBool() ? null : r.nextInt(3), role = r.nextBool() ? 'participant' : 'mentioned';
          final open = [
            for (final p in await w.s.q("SELECT payload_json FROM pending_confirmations WHERE card_id=? AND state='open' ORDER BY dedupe_key", [w.cards[card]]))
              (jsonDecode(p['payload_json'] as String) as Map)['alias'] as String,
          ];
          final alias = open.isEmpty ? name : open[r.nextInt(open.length)];
          final (what, result) = switch (r.nextInt(14)) {
            0 || 1 || 2 => ('确认新人 $card $alias', await w.confirmNew(card, alias)),
            3 || 4 => ('归到 $card $alias → $other', await w.confirmAs(card, alias, other)),
            5 => ('不是人 $card $alias', await w.notPerson(card, alias)),
            6 => ('换人 $card/$segment $name → $other', await w.change(card, name, segment: segment, to: other)),
            7 || 8 => ('改角色 $card/$segment $name $role', await w.change(card, name, segment: segment, role: role)),
            9 => ('删提及 $card/$segment $name', await w.change(card, name, segment: segment, delete: true)),
            10 => ('补人 $card/${segment ?? 0} $name', await w.add(card, segment ?? 0, name, role)),
            11 => ('恢复 $card/$segment $name', await w.reset(card, name, segment)),
            12 => ('撤销倒数若干条', await w.undo(r.nextInt(3))),
            _ => r.nextInt(3) == 0 ? ('合并 $name → $other', await w.merge(name, other)) : ('撤销最后一条', await w.undo()),
          };
          return '$what：$result';
        };

    for (var block = 0; block < 4; block++) {
      test('每组 10 个种子，第 ${block + 1} 组', () async {
        var done = 0, splits = 0;
        for (var seed = block * 10; seed < block * 10 + 10; seed++) {
          final plan = Random(seed), count = 2 + plan.nextInt(2);
          final setupSeed = plan.nextInt(1 << 30);
          final results = await parity((w) async {
            final r = Random(setupSeed);
            for (var i = 0; i < count; i++) {
              await w.publish(randomOutput(r));
              if (r.nextInt(3) == 0) await w.dropSpans(i);
            }
            for (var i = 0; i < 4; i++) {
              await randomStep(r.nextInt(1 << 30), cards: count)(w);
            }
            for (var i = 0; i < count; i++) {
              final text = (await w.s.q('SELECT content FROM cards WHERE id=?', [w.cards[i]])).single['content'] as String;
              final commas = [for (final m in '，'.allMatches(text)) m.end];
              if (commas.isNotEmpty && r.nextInt(4) > 0) {
                final at = commas[r.nextInt(commas.length)];
                final index = (await w.segments(i)).indexWhere((e) => (e['span_start'] as int) < at && at < (e['span_end'] as int));
                if (index >= 0 && await w.split(i, index, at) == 'ok') splits++;
              }
              if (r.nextInt(4) == 0) await w.join(i, 0);
            }
            for (var i = 0; i < 3; i++) {
              await randomStep(r.nextInt(1 << 30), cards: count)(w);
            }
            if (r.nextInt(4) == 0) await cardCommands(w.s).deleteCard(w.cards.last);
          }, [for (var i = 0; i < 14; i++) randomStep(plan.nextInt(1 << 30), cards: count)], name: '种子 $seed', sample: seed % 5 == 0 ? 'seed_${'$seed'.padLeft(2, '0')}' : null);
          done += results.where((x) => !x.contains('拒绝')).length;
        }
        expect(splits, greaterThan(5), reason: '随机场景里要有拆分');
        expect(done, greaterThan(25), reason: '随机操作里要有足够多真正执行的');
      });
    }
  });
}
