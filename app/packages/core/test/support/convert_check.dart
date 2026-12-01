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

/// 一张卡的人物结果、待确认与人物纠正的状态，不含行 id。
Future<List<String>> peopleResult(Store s, String cardId) async => [
      for (final (table, where) in const [
        ('card_people', ''),
        ('pending_confirmations', "AND kind IN ('new_person','person_choice')"),
        ('card_person_overrides', ''),
      ])
        ...[for (final r in await s.q('SELECT * FROM $table WHERE card_id=? $where ORDER BY rowid', [cardId])) '$table ${jsonEncode({...r}..remove('id')..remove('segment_local'))}'],
    ];

/// 前两层：认人输入逐项相同；首次重建的人物结果、待确认与纠正状态相同。
/// 用独立的时钟和 id、没有提交钩子，改动全部回滚：不影响被测代码。[broken]：测试故意弄坏的卡，旧代码同样重建不了。
/// 返回比较过的卡数。
Future<int> checkPeopleConversion(Store tested, {Set<String> broken = const {}}) {
  final s = Store(tested.db, FakeClock(tested.now), newId: sequentialIds('check'));
  // 有些测试故意弄坏库（合并链成环、触发器报错）：旧代码重建不了时，新代码也要报同样的错
  Future<Object> attempt(Future<List<String>> Function() body) async {
    try {
      return await dryRun(s, body);
    } catch (e) {
      return '失败：${'$e'.split('\n').first}';
    }
  }

  return dryRun(s, () async {
    final converted = await convertCardPeople(s);
    expect({for (final e in converted.skipped.entries) if (e.value != 'outdated') e.key}, broken, reason: '没有转换的卡：${converted.skipped}');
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
    return converted.cards.length;
  });
}
