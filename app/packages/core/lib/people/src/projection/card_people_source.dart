// 卡级人物来源的读写与认人状态（docs/extraction-retire-plan.md §3.2、§4）。表归 people；E2 起由人物宿主、卡片协作者和按天认人使用。
// 都在调用方的事务里执行。
import 'dart:convert';

import '../../../infra/src/db/store.dart';
import '../card_people_host.dart' show CardPeopleSource;
import '../domain/identity.dart';
import 'person_input.dart';

/// 同一代际失败满这么多次就不再自动认（改正文或手动重试后重新计）。
const maxPeopleFailures = 3;

/// 卡片 [c]（cards 表）+ 状态 [st] 上"要认"的条件：没删、没暂停、当前代际还没满足。
const peopleWantedSql = 'c.deleted_utc_ms IS NULL AND st.paused = 0 AND (st.observed_generation IS NULL OR st.observed_generation < st.generation)';

/// 当前代际已经放弃（失败封顶或服务错误退避用完）：不自动排，也不挡全天整理。
/// 用 IS 而不是 =：没失败过时 failed_generation 是空，`NOT (空 = 1 AND …)` 仍是空，会把没失败过的卡全排除掉。
const peopleGivenUpSql = 'st.failed_generation IS st.generation AND (st.failures >= $maxPeopleFailures OR st.service_failed = 1)';

Future<Row?> cardPeopleState(Store s, String cardId) async =>
    (await s.q('SELECT * FROM card_people_state WHERE card_id=?', [cardId])).firstOrNull;

/// 整卡替换认人来源。[segments] 是卡片坐标的段范围，[evidenceKeys] 与它一一对应。
Future<void> writeCardPeopleSource(Store s, String cardId, CardPeopleSource source) async {
  if (source.segments.length != source.evidenceKeys.length || source.segments.length != source.input.segmentTexts.length) {
    throw ArgumentError('段范围、证据标识与段原文的个数不一致');
  }
  for (final table in const ['card_person_refs', 'card_person_occurrences', 'card_person_segments']) {
    await s.x('DELETE FROM $table WHERE card_id=?', [cardId]);
  }
  for (final (i, r) in source.input.refs.indexed) {
    await s.x('INSERT INTO card_person_refs (card_id, ordinal, ref, surface, descriptor, alias_norm) VALUES (?, ?, ?, ?, ?, ?)',
        [cardId, i, r.ref, r.surface, r.descriptor, normalizePersonText(r.surface)]);
  }
  for (final (i, o) in source.input.occurrences.indexed) {
    await s.x('INSERT INTO card_person_occurrences (card_id, ordinal, ref, origin, segment, role, spans_json) VALUES (?, ?, ?, ?, ?, ?, ?)',
        [cardId, i, o.ref, o.origin, o.segment, o.role, jsonEncode([for (final a in o.spans) [a.$1, a.$2]])]);
  }
  for (final (i, a) in source.segments.indexed) {
    await s.x('INSERT INTO card_person_segments (card_id, segment, segment_start, segment_end, evidence_key) VALUES (?, ?, ?, ?, ?)',
        [cardId, i, a.$1, a.$2, source.evidenceKeys[i]]);
  }
}

/// 读回认人来源。[content] 是观察对应的那个版本的正文；没有段（没认过）返回 null。
Future<CardPeopleSource?> readCardPeopleSource(Store s, String cardId, String content) async {
  final segments = await s.q('SELECT segment_start, segment_end, evidence_key FROM card_person_segments WHERE card_id=? ORDER BY segment', [cardId]);
  if (segments.isEmpty) return null;
  final spans = [for (final r in segments) (r['segment_start'] as int, r['segment_end'] as int)];
  return (
    input: CardPersonInput(
      segmentTexts: [for (final a in spans) content.substring(a.$1, a.$2)],
      refs: [
        for (final r in await s.q('SELECT ref, surface, descriptor FROM card_person_refs WHERE card_id=? ORDER BY ordinal', [cardId]))
          PersonRef(r['ref'] as String, r['surface'] as String, r['descriptor'] as String),
      ],
      occurrences: [
        for (final r in await s.q('SELECT ref, origin, segment, role, spans_json FROM card_person_occurrences WHERE card_id=? ORDER BY ordinal', [cardId]))
          r['origin'] == 'fact'
              ? PersonOccurrence.fact(r['ref'] as String, r['segment'] as int)
              : PersonOccurrence.mention(r['ref'] as String, r['segment'] as int, r['role'] as String? ?? 'mentioned',
                  [for (final a in (jsonDecode(r['spans_json'] as String) as List).cast<List>()) (a[0] as int, a[1] as int)]),
      ],
    ),
    evidenceKeys: [for (final r in segments) r['evidence_key'] as String],
    segments: spans,
  );
}

/// 提出一次认人：代际 +1（没有状态行时新建，代际 1）。[urgent] = 手动，不等到期。[paused] 非空时同时改用户暂停。
/// 旧观察照样留着、继续显示，直到新结果发布；旧代际的失败记录随之作废。
Future<void> requestCardPeople(Store s, String cardId, {bool urgent = false, bool? paused}) => s.x(
      'INSERT INTO card_people_state (card_id, requested_utc_ms, paused) VALUES (?1, ?2, ?3) '
      'ON CONFLICT(card_id) DO UPDATE SET generation=generation+1, requested_utc_ms=?2, paused=COALESCE(?4, paused)',
      [cardId, urgent ? 0 : s.now, (paused ?? false) ? 1 : 0, paused == null ? null : (paused ? 1 : 0)],
    );

/// 从回收站恢复时，旧观察仍是卡片当前版本就直接复用，并记为已满足当前代际。返回 true = 复用了（调用方接着重建）。
Future<bool> reuseCardPeople(Store s, String cardId) async =>
    await s.x(
      'UPDATE card_people_state SET observed_generation=generation WHERE card_id=? AND observation_id IS NOT NULL '
      'AND card_revision=(SELECT revision FROM cards WHERE id=?)',
      [cardId, cardId],
    ) ==
    1;

/// 发布一次认人：换掉来源，写新的观察标识，清掉失败记录。调用方已核对卡片没删、[revision] 与 [generation] 都还是当前值、没暂停，
/// 并接着重建这张卡的人物结果。返回新的观察标识。
Future<String> publishCardPeople(Store s, String cardId,
    {required CardPeopleSource source, required int revision, required int generation, required String from}) async {
  await writeCardPeopleSource(s, cardId, source);
  final id = s.newId();
  final n = await s.x(
    'UPDATE card_people_state SET observation_id=?, card_revision=?, source=?, observed_generation=?, observed_utc_ms=?, '
    'failed_generation=NULL, failures=0, service_failed=0, last_error=NULL WHERE card_id=? AND generation=?',
    [id, revision, from, generation, s.now, cardId, generation],
  );
  if (n != 1) throw StateError('认人代际已变，不能发布');
  return id;
}

/// 这张卡在 [generation] 认人失败一次（结果不合格或缺了它）。代际已变就不记。
Future<void> failCardPeople(Store s, String cardId, {required int generation, required String error}) => s.x(
      'UPDATE card_people_state SET failures=CASE WHEN failed_generation=generation THEN failures ELSE 0 END + 1, '
      'service_failed=CASE WHEN failed_generation=generation THEN service_failed ELSE 0 END, failed_generation=generation, last_error=? '
      'WHERE card_id=? AND generation=?',
      [error, cardId, generation],
    );

/// 服务错误的退避用完：当前代际不再自动认；服务恢复（[clearServiceFailures]）或提出新的代际后再试。不算认人失败次数。
Future<void> failCardPeopleService(Store s, String cardId, {required int generation, required String error}) => s.x(
      'UPDATE card_people_state SET failures=CASE WHEN failed_generation=generation THEN failures ELSE 0 END, '
      'service_failed=1, failed_generation=generation, last_error=? WHERE card_id=? AND generation=?',
      [error, cardId, generation],
    );

/// 服务恢复（保存密钥、充值后继续）：清掉服务失败标记，失败次数不动。
Future<int> clearServiceFailures(Store s) => s.x('UPDATE card_people_state SET service_failed=0 WHERE service_failed=1');
