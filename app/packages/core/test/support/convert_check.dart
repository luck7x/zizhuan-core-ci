// 第 5 步的对拍（docs/extraction-retire-plan.md §5.5）：冻结转换器 + 新来源表，与逐卡识别的结果逐项比较。删旧识别时一起删。
import 'dart:convert';

import 'package:test/test.dart';
import 'package:zizhuan_core/base/src/clock.dart';
import 'package:zizhuan_core/base/src/ids.dart';
import 'package:zizhuan_core/infra/src/db/store.dart';
import 'package:zizhuan_core/legacy/extraction/src/projection/card_people_host.dart';
import 'package:zizhuan_core/legacy/extraction/src/projection/rebuild.dart';
import 'package:zizhuan_core/people/src/card_people_host.dart';
import 'package:zizhuan_core/people/src/card_people_source_host.dart';
import 'package:zizhuan_core/people/src/db/card_people_source_migration.dart';
import 'package:zizhuan_core/people/src/projection/card_people_source.dart';
import 'package:zizhuan_core/people/src/projection/person_input.dart';

class _Rollback implements Exception {
  const _Rollback();
}

/// 在事务里执行后整笔回滚，只带回结果。
Future<T> dryRun<T>(Store s, Future<T> Function() body) async {
  late T out;
  try {
    await s.tx(() async {
      out = await body();
      throw const _Rollback();
    });
  } on _Rollback {
    // 故意回滚
  }
  return out;
}

CardPeopleSource sourceOf(String content, ConvertedCard c) => (
      input: CardPersonInput(
        segmentTexts: [for (final a in c.source.segments) content.substring(a.$1, a.$2)],
        refs: [for (final r in c.source.refs) PersonRef(r.ref, r.surface, r.descriptor)],
        occurrences: [
          for (final o in c.source.occurrences)
            o.origin == 'fact' ? PersonOccurrence.fact(o.ref, o.segment) : PersonOccurrence.mention(o.ref, o.segment, o.role!, o.spans),
        ],
      ),
      evidenceKeys: c.source.evidenceKeys,
      segments: c.source.segments,
    );

/// 写入转换结果（升级步骤要做的事，E2 在迁移里用裸 SQL 写）。
Future<void> writeConverted(Store s, ConvertedPeople converted) async {
  final states = await convertPeopleStates(s, {for (final c in converted.cards) c.cardId: c.observedGeneration}, nowUtcMs: s.now);
  for (final st in states) {
    await s.x('INSERT INTO card_people_state (card_id, generation, paused, failed_generation, failures, last_error) VALUES (?, ?, ?, ?, ?, ?)',
        [st.cardId, st.generation, st.paused ? 1 : 0, if (st.capped) ...[st.generation, maxPeopleFailures, 'upgrade'] else ...[null, 0, null]]);
  }
  for (final c in converted.cards) {
    final card = (await s.q('SELECT content FROM cards WHERE id=?', [c.cardId])).single;
    await writeCardPeopleSource(s, c.cardId, sourceOf(card['content'] as String, c));
    await s.x("UPDATE card_people_state SET observation_id=?, card_revision=?, source='legacy', observed_generation=? WHERE card_id=?",
        [c.observationId, c.revision, c.observedGeneration, c.cardId]);
  }
  for (final id in await convertSegmentLocal(s)) {
    await s.x('UPDATE card_person_overrides SET segment_local=1 WHERE id=?', [id]);
  }
}

Object _json(CardPeopleSource x) => {
      'texts': x.input.segmentTexts,
      'segments': [for (final a in x.segments) '$a'],
      'keys': x.evidenceKeys,
      'refs': [for (final r in x.input.refs) '${r.ref}|${r.surface}|${r.descriptor}'],
      'occurrences': [for (final o in x.input.occurrences) '${o.origin}|${o.ref}|${o.segment}|${o.role}|${o.spans}'],
    };

/// 一张卡的人物结果、待确认与人物纠正。只有可重建的人物结果不含行 id；待确认和纠正的 id 有历史引用，必须保持不变。
Future<List<String>> peopleResult(Store s, String cardId) async => [
      for (final (table, where, ignored) in const [
        ('card_people', '', 'id'),
        ('pending_confirmations', "AND kind IN ('new_person','person_choice')", ''),
        ('card_person_overrides', '', 'segment_local'), // 升级时才标上的列
      ])
        ...[for (final r in await s.q('SELECT * FROM $table WHERE card_id=? $where ORDER BY rowid', [cardId])) '$table ${jsonEncode({...r}..remove(ignored))}'],
    ];

/// 故意弄坏库（合并链成环、触发器报错）的测试，弄坏后在这里写上旧代码重建会报的错。只对紧接着的一次对拍有效。
/// 没写却失败、写了却没失败、新代码没报同样的错，都算不通过。
String? expectedRebuildFailure;

/// 前两层：认人输入逐项相同；首次重建的人物结果、待确认与纠正相同。除了改过还没重新识别的，每张卡都必须能转换。
/// 用独立的时钟和 id、没有提交钩子，改动全部回滚：不影响被测代码。返回比较过的卡数。
Future<int> checkPeopleConversion(Store tested) {
  final s = Store(tested.db, FakeClock(tested.now), newId: sequentialIds('check'));
  final expected = expectedRebuildFailure;
  expectedRebuildFailure = null;
  var failures = 0;
  Future<List<String>> attempt(Future<List<String>> Function() body) async {
    try {
      // 新建的行两边用掉的 id 个数不同，换成同一个记号；原有行的 id 照样比较
      return [for (final r in await dryRun(s, body)) r.replaceAll(RegExp(r'\bcheck\d+\b'), '新建的行')];
    } catch (e) {
      final message = '$e'.split('\n').first;
      if (expected == null || !message.contains(expected)) rethrow;
      failures++;
      return ['失败：$message'];
    }
  }

  return dryRun(s, () async {
    final converted = await convertCardPeople(s);
    expect(converted.skipped.values.where((reason) => reason != 'outdated'), isEmpty, reason: '没有转换的卡：${converted.skipped}');
    await writeConverted(s, converted); // 旧代码不读这些表，先写不影响它的结果
    for (final c in converted.cards) {
      final card = (await s.q('SELECT * FROM cards WHERE id=?', [c.cardId])).single;
      final legacy = _json(await dryRun(s, () => const ExtractionCardPeopleHost().source(s, card)));
      expect(_json(sourceOf(card['content'] as String, c)), legacy, reason: '认人输入：${c.cardId}');
      expect(_json(await const SourceCardPeopleHost().source(s, card)), legacy, reason: '写入再读回：${c.cardId}');
      final before = await attempt(() async {
        await rebuildProjection(s, c.cardId, allowPartial: true); // 大事、关系失败不影响人物
        return peopleResult(s, c.cardId);
      });
      final after = await attempt(() async {
        if (await rebuildCardPeople(s, c.cardId) != (card['deleted_utc_ms'] == null)) throw StateError('没有按预期重建');
        return peopleResult(s, c.cardId);
      });
      expect(after, before, reason: '首次重建：${c.cardId}');
    }
    expect(failures > 0, expected != null, reason: '登记了会失败，就要真的失败');
    return converted.cards.length;
  });
}
