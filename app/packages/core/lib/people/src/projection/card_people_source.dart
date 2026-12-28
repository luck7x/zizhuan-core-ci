// 卡级人物来源的读写与认人状态（docs/extraction-retire-plan.md §3.2、§4）。表归 people；求值、重建、命令、卡片协作者和按天认人都用这里。
// 都在调用方的事务里执行。
import 'dart:convert';

import '../../../infra/src/db/store.dart';
import '../domain/day_people_check.dart';
import '../domain/identity.dart';
import 'person_input.dart';

/// 认人来源的内容。证据键、段范围（卡片原文坐标）与 [input] 的段按段序一一对应。
typedef CardPeopleContent = ({CardPersonInput input, List<String> evidenceKeys, List<(int, int)> segments});

/// 打开面板时看到的卡片版本、观察标识与代际；命令执行时三样都要还是它，否则拒绝（stale）。
typedef PeopleVersion = ({int revision, String observationId, int generation});

/// 一张卡当前有效的认人来源。求值（选目标、恢复预览）、重建、命令核对都从同一份取，不会各读各的。
/// [wholeCard] = 整卡一段（按天认人）：启用绑定延续，只针对一段的旧纠正不套用。老卡是升级时的有效切段。
typedef CardPeopleSource = ({CardPeopleContent content, PeopleVersion version, bool wholeCard});

/// 同一代际失败满这么多次就不再自动认（改正文或手动重试后重新计）。
const maxPeopleFailures = 3;

/// 卡片 [c]（cards 表）+ 状态 [st] 上"要认"的条件：没删、没暂停、当前代际还没满足。
const peopleWantedSql = 'c.deleted_utc_ms IS NULL AND st.paused = 0 AND (st.observed_generation IS NULL OR st.observed_generation < st.generation)';

/// 当前代际已经放弃（失败封顶或服务错误退避用完）：不自动排，也不挡全天整理。
/// 用 IS 而不是 =：没失败过时 failed_generation 是空，`NOT (空 = 1 AND …)` 仍是空，会把没失败过的卡全排除掉。
const peopleGivenUpSql = 'st.failed_generation IS st.generation AND (st.failures >= $maxPeopleFailures OR st.service_failed = 1)';

Future<Row?> cardPeopleState(Store s, String cardId) async =>
    (await s.q('SELECT * FROM card_people_state WHERE card_id=?', [cardId])).firstOrNull;

/// 一张卡的认人输出（name / note / role）→ 来源内容：核对原文、算好位置，整卡一段。按天认人、示例数据和测试都用它。
CardPeopleContent dayPeopleContent(String cardId, String text, List<Map> raw) => (
      input: dayPeopleInput(text, resolveDayPeople(text, raw).people),
      evidenceKeys: ['card:$cardId'],
      segments: [(0, text.length)],
    );

/// 反过来：来源内容 → 认人条目（写法、说明、在不在场、对到的人），换写法之后重新求位置用。
List<Map> rawOfContent(CardPeopleContent c) => [
      for (final r in c.input.refs)
        if ([for (final o in c.input.occurrences) if (o.origin == 'mention' && o.ref == r.ref) o.role] case final roles when roles.isNotEmpty)
          {'name': r.surface, 'note': r.descriptor, 'role': roles.contains('participant') ? 'with' : 'mentioned', 'hint': r.hint},
    ];

/// 正文里的写法换过了（名字校对）：来源换成新正文的，跟到新版本；认人的代际不动——不用再认一遍，原来要求的重新认人也照旧。
Future<void> replaceCardPeople(Store s, String cardId, {required CardPeopleContent source, required int revision}) async {
  await writeCardPeopleContent(s, cardId, source);
  await s.x("UPDATE card_people_state SET observation_id=?, card_revision=?, source='day_people' WHERE card_id=?", [s.newId(), revision, cardId]);
}

/// 整卡替换认人来源。
Future<void> writeCardPeopleContent(Store s, String cardId, CardPeopleContent source) async {
  if (source.segments.length != source.evidenceKeys.length || source.segments.length != source.input.segmentTexts.length) {
    throw ArgumentError('段范围、证据标识与段原文的个数不一致');
  }
  for (final table in const ['card_person_refs', 'card_person_occurrences', 'card_person_segments']) {
    await s.x('DELETE FROM $table WHERE card_id=?', [cardId]);
  }
  for (final (i, r) in source.input.refs.indexed) {
    await s.x('INSERT INTO card_person_refs (card_id, ordinal, ref, surface, descriptor, alias_norm, hint_person_id) VALUES (?, ?, ?, ?, ?, ?, ?)',
        [cardId, i, r.ref, r.surface, r.descriptor, normalizePersonText(r.surface), r.hint.isEmpty ? null : r.hint]);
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

/// 卡片 [card]（cards 的当前行）现在有效的认人来源：没删，而且观察就是当前版本的；否则返回 null。
Future<CardPeopleSource?> currentCardPeople(Store s, Row card) async {
  final id = card['id'] as String, revision = card['revision'] as int, st = await cardPeopleState(s, id);
  if (card['deleted_utc_ms'] != null || st == null || st['observation_id'] == null || st['card_revision'] != revision) return null;
  final content = await readCardPeopleContent(s, id, card['content'] as String);
  if (content == null) return null;
  return (
    content: content,
    version: (revision: revision, observationId: st['observation_id'] as String, generation: st['generation'] as int),
    wholeCard: st['source'] == 'day_people',
  );
}

/// 读回认人来源的内容。[content] 是观察对应的那个版本的正文；没有段（没认过）返回 null。
Future<CardPeopleContent?> readCardPeopleContent(Store s, String cardId, String content) async {
  final segments = await s.q('SELECT segment_start, segment_end, evidence_key FROM card_person_segments WHERE card_id=? ORDER BY segment', [cardId]);
  if (segments.isEmpty) return null;
  final spans = [for (final r in segments) (r['segment_start'] as int, r['segment_end'] as int)];
  return (
    input: CardPersonInput(
      segmentTexts: [for (final a in spans) content.substring(a.$1, a.$2)],
      refs: [
        for (final r in await s.q('SELECT ref, surface, descriptor, hint_person_id FROM card_person_refs WHERE card_id=? ORDER BY ordinal', [cardId]))
          PersonRef(r['ref'] as String, r['surface'] as String, r['descriptor'] as String, (r['hint_person_id'] as String?) ?? ''),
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

/// 2026-12-15 人物知识层（docs/person-knowledge-plan.md §2）：旧版逐卡识别留下的卡（来源 legacy、当前代际已满足、没暂停、没删）
/// 按新的认人重新认一遍（下一代际，到期规则照常）。App 启动时调；认过后来源就不是 legacy，不会重复。返回提出的张数。
Future<int> requestLegacyPeople(Store s) => s.x(
      "UPDATE card_people_state SET generation=generation+1, requested_utc_ms=? WHERE source='legacy' AND paused=0 AND observed_generation=generation "
      'AND card_id IN (SELECT id FROM cards WHERE deleted_utc_ms IS NULL)',
      [s.now],
    );

/// 0.7 名字校对（docs/autobiography-plan.md §7.1 A7）：所有没删、没暂停的卡按新的认人重读一遍（以前失败封顶、不再自动认的也一起）。返回提出的张数。
Future<int> requestAllPeople(Store s) => s.x(
      'UPDATE card_people_state SET generation=generation+1, requested_utc_ms=? WHERE paused=0 AND card_id IN (SELECT id FROM cards WHERE deleted_utc_ms IS NULL)',
      [s.now],
    );

/// 提出一次认人：代际 +1（没有状态行时新建，代际 1）。[urgent] = 手动，不等到期。[paused] 非空时同时改用户暂停。
/// 旧观察照样留着、继续显示，直到新结果发布；旧代际的失败记录随之作废。
Future<void> requestCardPeople(Store s, String cardId, {bool urgent = false, bool? paused}) => s.x(
      'INSERT INTO card_people_state (card_id, requested_utc_ms, paused) VALUES (?1, ?2, ?3) '
      'ON CONFLICT(card_id) DO UPDATE SET generation=generation+1, requested_utc_ms=?2, paused=COALESCE(?4, paused)',
      [cardId, urgent ? 0 : s.now, (paused ?? false) ? 1 : 0, paused == null ? null : (paused ? 1 : 0)],
    );

/// 发布一次认人：换掉来源，写新的观察标识，清掉失败记录。调用方已核对卡片没删、[revision] 与 [generation] 都还是当前值、没暂停，
/// 并接着重建这张卡的人物结果。返回新的观察标识。
Future<String> publishCardPeople(Store s, String cardId,
    {required CardPeopleContent source, required int revision, required int generation, required String from}) async {
  await writeCardPeopleContent(s, cardId, source);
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

/// 用户停下重新认人：[date] 那天要求了、还没轮到的卡不重新认了，原来认出来的照旧有效（正在认的那一批让它认完；改过正文、从没认过的照常要认）。
/// 返回改回去的卡（调用方重建一次，打开的待确认才对得上）。在调用方的事务里。
Future<List<String>> keepObservedPeople(Store s, String date) async => [
      for (final r in await s.xr(
          'UPDATE card_people_state SET generation=observed_generation WHERE observed_generation=generation-1 AND card_id IN '
          '(SELECT c.id FROM cards c WHERE c.record_date=? AND c.deleted_utc_ms IS NULL AND c.revision=card_people_state.card_revision) AND card_id NOT IN '
          "(SELECT b.card_id FROM day_people_batch b JOIN processing_jobs j ON j.id=b.job_id WHERE j.state='running') RETURNING card_id",
          [date]))
        r['card_id'] as String,
    ];
