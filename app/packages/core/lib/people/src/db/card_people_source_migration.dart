// 逐卡识别 → 按天认人（docs/extraction-retire-plan.md §5）：冻结转换器只读旧表、算出要写的东西；
// [migrateCardPeople] 在 v14 → v15 里写入并收尾（§4、§5.4）。
// 迁移专用、冻结：切段重定位和输入转换照搬当时 segmentation.dart 与 person_input_from_extract.dart 里认人用到的部分
// （不含发生时间的计算），不调用会继续演进的业务代码。测试逐项对拍（§5.5）。
import 'dart:convert';
import 'dart:math' show max;

import '../../../base/src/clock.dart';
import '../../../base/src/ids.dart';
import '../../../base/src/logical_day.dart' show utcMsToWall;
import '../../../base/src/text/spans.dart';
import '../../../infra/src/db/database.dart';
import '../../../infra/src/db/store.dart';
import '../domain/identity.dart' show normalizePersonText;

typedef FrozenRef = ({String ref, String surface, String descriptor});
typedef FrozenOccurrence = ({String ref, String origin, int segment, String? role, List<(int, int)> spans});

/// 认人来源：段（卡片坐标）、各段的证据标识、声明、出现。
typedef FrozenSource = ({List<(int, int)> segments, List<String> evidenceKeys, List<FrozenRef> refs, List<FrozenOccurrence> occurrences});

typedef ConvertedCard = ({String cardId, String observationId, int revision, int observedGeneration, FrozenSource source});

/// [capped] = 老卡不自动认：等用户编辑或手动点。
typedef ConvertedState = ({String cardId, int generation, bool paused, bool capped});
typedef ConvertedRelation = ({String a, String b, String kind, int directed, String period});

/// [skipped]：没有转换的卡和原因。outdated 改过还没重新识别；outputs 缺阶段输出；
/// json 不是 JSON；shape 缺字段或类型不对；mismatch 段、引用或人工拆合对不上。
/// 只影响那一张卡：不显示旧的人物结果，等重新认人。
typedef ConvertedPeople = ({List<ConvertedCard> cards, Map<String, String> skipped});

/// 升级后只自动认最近这么多天里还没有当前结果的卡，避免一次性大量请求。
const convertRecentDays = 7;

/// v14 → v15：写入转换结果，再收尾。在 card_people 与认人建议换列之前调用（建议的取舍要看旧的 source_run_id）。
/// 升级链整体是一个事务（database.dart），这里直接写库。外键关着，级联删除不生效：子表要先自己删。
Future<void> migrateCardPeople(AppDb db, {required int nowUtcMs, IdGen newId = uuidV7}) async {
  final s = Store(db, FakeClock(nowUtcMs)); // 只用来读
  final people = await convertCardPeople(s);
  final observed = {for (final c in people.cards) c.cardId: c};
  final states = await convertPeopleStates(s, {for (final c in people.cards) c.cardId: c.observedGeneration}, nowUtcMs: nowUtcMs);
  final segmentLocal = await convertSegmentLocal(s), relations = await convertRelations(s);

  // v14 的这几张表还没有代码写过，应当是空的；先清空，免得万一有残留撞主键、整次升级失败
  for (final table in const ['card_people_state', 'card_person_refs', 'card_person_occurrences', 'card_person_segments']) {
    await db.customStatement('DELETE FROM $table');
  }
  for (final st in states) {
    final c = observed[st.cardId];
    await db.customStatement(
      'INSERT INTO card_people_state (card_id, generation, requested_utc_ms, observed_generation, observation_id, card_revision, source, '
      'paused, failed_generation, failures, last_error) VALUES (?, ?, 0, ?, ?, ?, ?, ?, ?, ?, ?)',
      [
        st.cardId, st.generation, c?.observedGeneration, c?.observationId, c?.revision, c == null ? null : 'legacy', st.paused ? 1 : 0,
        // 老卡等用户编辑或手动点：写成当前代际已封顶（card_people_source.dart 的 maxPeopleFailures，冻结为 3）
        if (st.capped) ...[st.generation, 3, 'upgrade'] else ...[null, 0, null],
      ],
    );
  }
  for (final c in people.cards) {
    for (final (i, r) in c.source.refs.indexed) {
      await db.customStatement('INSERT INTO card_person_refs (card_id, ordinal, ref, surface, descriptor, alias_norm) VALUES (?, ?, ?, ?, ?, ?)',
          [c.cardId, i, r.ref, r.surface, r.descriptor, normalizePersonText(r.surface)]); // 与查询时用同一个规范化，不冻结
    }
    for (final (i, o) in c.source.occurrences.indexed) {
      await db.customStatement('INSERT INTO card_person_occurrences (card_id, ordinal, ref, origin, segment, role, spans_json) VALUES (?, ?, ?, ?, ?, ?, ?)',
          [c.cardId, i, o.ref, o.origin, o.segment, o.role, jsonEncode([for (final a in o.spans) [a.$1, a.$2]])]);
    }
    for (final (i, a) in c.source.segments.indexed) {
      await db.customStatement('INSERT INTO card_person_segments (card_id, segment, segment_start, segment_end, evidence_key) VALUES (?, ?, ?, ?, ?)',
          [c.cardId, i, a.$1, a.$2, c.source.evidenceKeys[i]]);
    }
  }
  for (final id in segmentLocal) {
    await db.customStatement('UPDATE card_person_overrides SET segment_local=1 WHERE id=?', [id]);
  }
  for (final r in relations) {
    await db.customStatement(
        'INSERT INTO user_relations (relation_key, a_person_id, b_person_id, kind, directed, period, state, created_utc_ms) '
        "VALUES (?, ?, ?, ?, ?, ?, 'active', ?)",
        [newId(), r.a, r.b, r.kind, r.directed, r.period, nowUtcMs]);
  }

  // 大事、关系的旧结果不再重建，留着会一直引用人物，撤销"确认新人物"时收不掉这个人。关系已在上面转好；先删子表
  for (final table in const ['milestone_people', 'milestones', 'relations', 'candidate_relations']) {
    await db.customStatement('DELETE FROM $table');
  }
  // 没做完的逐卡识别任务取消，清租约
  await db.customStatement(
      "UPDATE processing_jobs SET state='cancelled', lease_token=NULL, lease_until_utc_ms=NULL, last_error_class='extraction_retired', finished_utc_ms=? "
      "WHERE kind='analyze_card' AND state NOT IN ('done','dead','cancelled')",
      [nowUtcMs]);
  // 打开的待确认：只有版本、代际都和卡片当前值相同，而且卡片有观察的人物待确认留下，写入新的代际与标识；其余过期，不能让本来过期的重新生效。
  // payload 坏了（不是 JSON 对象）的也过期：json_set 遇到坏 JSON 会报错，CASE 保证先判断
  await db.customStatement(
      "UPDATE pending_confirmations SET state='expired', resolved_utc_ms=? WHERE state='open' AND (kind IN ('occasion','time') "
      "OR (kind IN ('new_person','person_choice') AND NOT EXISTS (SELECT 1 FROM cards c JOIN card_people_state st ON st.card_id=c.id "
      'WHERE c.id=pending_confirmations.card_id AND st.observation_id IS NOT NULL AND c.revision=pending_confirmations.card_revision '
      'AND c.analysis_generation=pending_confirmations.generation '
      "AND CASE WHEN json_valid(pending_confirmations.payload_json) THEN json_type(pending_confirmations.payload_json)='object' ELSE 0 END)))",
      [nowUtcMs]);
  await db.customStatement(
      'UPDATE pending_confirmations SET generation=(SELECT st.generation FROM card_people_state st WHERE st.card_id=pending_confirmations.card_id), '
      "payload_json=(SELECT json_set(pending_confirmations.payload_json, '\$.generation', st.generation, '\$.observation_id', st.observation_id) "
      'FROM card_people_state st WHERE st.card_id=pending_confirmations.card_id) '
      "WHERE state='open' AND kind IN ('new_person','person_choice')");
  // 认人建议只是缓存：只留下来自当前观察、又没有新的认人在等的，其余以后重新生成
  await db.customStatement('DELETE FROM person_resolution_suggestions WHERE NOT EXISTS (SELECT 1 FROM card_people_state st '
      'WHERE st.card_id=person_resolution_suggestions.card_id AND st.observation_id=person_resolution_suggestions.source_run_id '
      'AND st.observed_generation=st.generation)');
  // 搜索不再有事件文档：全部搜索触发器先删，换完列再按新定义建回来
  for (final r in await db.customSelect("SELECT name FROM sqlite_master WHERE type='trigger' AND name GLOB 'search_dirty_*'").get()) {
    await db.customStatement('DROP TRIGGER "${r.data['name']}"');
  }
  await db.customStatement("DELETE FROM search_index WHERE kind='event'");
  await db.customStatement("DELETE FROM search_dirty WHERE kind='event'");
}

/// 老卡片的人物观察（§5.1）：轮次版本 = 卡片版本、两份阶段输出齐全、算出的段与 events 一致（含回收站里的卡）。
Future<ConvertedPeople> convertCardPeople(Store s) async {
  final cards = <ConvertedCard>[], skipped = <String, String>{};
  for (final c in await s.q('SELECT c.id, c.content, c.revision, c.current_run_id, r.card_revision, r.generation FROM cards c '
      'JOIN analysis_runs r ON r.id = c.current_run_id ORDER BY c.id')) {
    final id = c['id'] as String, run = c['current_run_id'];
    if (c['card_revision'] != c['revision']) {
      skipped[id] = 'outdated';
      continue;
    }
    final outputs = await s.q("SELECT stage, payload_json FROM run_outputs WHERE run_id=? AND stage IN ('extract', 'time')", [run]);
    if (outputs.length != 2) {
      skipped[id] = 'outputs';
      continue;
    }
    final events = await s.q(
        'SELECT event_key, span_start, span_end FROM events WHERE card_id=? AND source_revision=? AND source_run_id=? ORDER BY ordinal', [id, c['revision'], run]);
    final split = await s.q("SELECT value_json FROM user_overrides WHERE card_id=? AND target_kind='segmentation' AND operation='set' "
        "AND revoked_utc_ms IS NULL AND remap_state IN ('ok','remapped') ORDER BY created_utc_ms DESC, id DESC LIMIT 1", [id]);
    // 旧代码重建这样的卡同样会失败：只跳过它，不让一条坏数据使整次升级失败。
    // 查询都在上面，这里只有纯计算，只接坏数据会引起的几种错误；SQL 错误和其它意外照常抛出，升级整体回滚
    try {
      cards.add(_convert(c, {for (final o in outputs) o['stage']: o['payload_json']}, events, split.firstOrNull?['value_json']));
    } on FormatException {
      skipped[id] = 'json';
    } on TypeError {
      skipped[id] = 'shape';
    } on StateError {
      skipped[id] = 'mismatch';
    } on RangeError {
      skipped[id] = 'mismatch';
    }
  }
  return (cards: cards, skipped: skipped);
}

ConvertedCard _convert(Row card, Map<Object?, Object?> outputs, List<Row> events, Object? split) {
  final source = frozenCardInput(card['content'] as String, jsonDecode(outputs['extract'] as String) as Map, jsonDecode(outputs['time'] as String) as Map,
      split == null ? null : ((jsonDecode(split as String) as Map)['boundaries'] as List).cast<Map>());
  if (!_same(source.segments, [for (final e in events) (e['span_start'] as int, e['span_end'] as int)])) throw StateError('段与事件不一致');
  // 转换得出来、但以后每次重建都会越界的，也不存
  if (source.occurrences.any((o) => o.origin == 'mention' && (o.segment < 0 || o.segment >= source.segments.length))) throw StateError('提及所在的段不存在');
  return (
    cardId: card['id'] as String, observationId: card['current_run_id'] as String,
    revision: card['revision'] as int, observedGeneration: card['generation'] as int,
    source: (segments: source.segments, evidenceKeys: [for (final e in events) e['event_key'] as String], refs: source.refs, occurrences: source.occurrences),
  );
}

bool _same(List<(int, int)> a, List<(int, int)> b) => a.length == b.length && [for (var i = 0; i < a.length; i++) a[i] == b[i]].every((x) => x);

/// 每张卡的认人状态（§5.2）：代际沿用（旧表不保证轮次的代际不超过卡片，取大的，免得违反新表约束、整次升级失败）；[observed] = 有当前版本观察的卡与它满足的代际。
/// 用户暂停只认没有匹配任务因密钥 / 余额 / 被拦截停下的 paused；不看全局的服务暂停标记（可能是别的卡触发的）。
Future<List<ConvertedState>> convertPeopleStates(Store s, Map<String, int> observed, {required int nowUtcMs}) async {
  final recent = utcMsToWall('Asia/Shanghai', nowUtcMs - convertRecentDays * 86400000).toIso8601String().substring(0, 10);
  return [
    for (final c in await s.q("SELECT c.id, c.record_date, c.analysis_generation, c.analysis_state = 'paused' AND NOT EXISTS ("
        "SELECT 1 FROM processing_jobs j WHERE j.kind='analyze_card' AND j.subject_id=c.id AND j.target_revision=c.revision "
        "AND j.generation=c.analysis_generation AND j.state<>'cancelled' "
        "AND j.last_error_class IN ('auth','paymentRequired','blockedUserAgent','credentials')) AS paused FROM cards c ORDER BY c.id"))
      if (max(c['analysis_generation'] as int, observed[c['id']] ?? 1) case final generation)
        (
          cardId: c['id'] as String,
          generation: generation,
          paused: c['paused'] == 1,
          capped: observed[c['id']] != generation && (c['record_date'] as String).compareTo(recent) < 0,
        ),
  ];
}

/// 只针对一段的人物纠正（§5.1 第 3 条，含已作废的）：换人、改角色、删提及，所在的卡分成了多段。
/// 段数按现有的事件行数算；没转换的卡（改过还没重新识别）也一样，它们接着就会换成整卡一段。没有事件行、无法判断的也标上。
Future<List<String>> convertSegmentLocal(Store s) async => [
      for (final r in await s.q("SELECT o.id FROM card_person_overrides o WHERE o.target_kind='mention' "
          'AND (SELECT COUNT(*) FROM events e WHERE e.card_id=o.card_id) <> 1 ORDER BY o.id'))
        r['id'] as String,
    ];

/// 日记里明说的关系（§5.3）→ 要新建的用户关系。
Future<List<ConvertedRelation>> convertRelations(Store s) async {
  final people = {for (final p in await s.q('SELECT id, merged_into, archived_utc_ms FROM people')) p['id'] as String: p};
  String? last(String id) {
    final seen = <String>{};
    for (var at = id; seen.add(at);) {
      final p = people[at];
      if (p == null) return null;
      if (p['merged_into'] == null) return at;
      at = p['merged_into'] as String;
    }
    return null; // 合并链成环：旧数据坏了，这条不转
  }

  ConvertedRelation? key(Row r) {
    var a = last(r['a_person_id'] as String), b = last(r['b_person_id'] as String);
    final directed = r['directed'] as int;
    if (a == null || b == null || a == b) return null;
    if (directed == 0 && a.compareTo(b) > 0) (a, b) = (b, a); // 合并后可能换了顺序：无向的两端按 id 排
    return (a: a, b: b, kind: r['kind'] as String, directed: directed, period: r['period'] as String);
  }

  final rejected = {for (final r in await s.q("SELECT rule_key FROM rejection_rules WHERE kind='relation' AND revoked_utc_ms IS NULL")) r['rule_key']};
  final existing = {for (final r in await s.q("SELECT * FROM user_relations WHERE state='active'")) ?key(r)};
  final out = <ConvertedRelation>[];
  // 只认当前版本、当前轮次、没在回收站的卡；改过还没重新识别的不转，避免把过期的关系永久存下来
  for (final r in await s.q('SELECT r.a_person_id, r.b_person_id, r.kind, r.directed, r.period, f.signature FROM relations r '
      "JOIN fact_identities f ON f.fact_key=r.fact_key AND f.state='active' "
      'JOIN events e ON e.event_key=r.source_event_key JOIN cards c ON c.id=e.card_id AND c.deleted_utc_ms IS NULL '
      "AND c.revision=e.source_revision AND c.current_run_id=e.source_run_id WHERE r.basis='explicit' "
      "AND NOT EXISTS (SELECT 1 FROM user_relations u WHERE u.replaces_fact_key=r.fact_key AND u.state='active') "
      // 与 facts.dart 相同：待复核、找不到位置的删除不生效，这条关系现在照样显示
      "AND NOT EXISTS (SELECT 1 FROM user_overrides o WHERE o.card_id=c.id AND o.fact_key=r.fact_key AND o.target_kind IN ('milestone','relation') "
      "AND o.operation='delete' AND o.revoked_utc_ms IS NULL AND o.remap_state IN ('ok','remapped')) ORDER BY c.input_utc_ms, c.id, r.rowid")) {
    if (rejected.contains(r['signature'])) continue; // 拒绝按创建时的签名（合并前的两端）
    final k = key(r);
    if (k == null || people[k.a]!['archived_utc_ms'] != null || people[k.b]!['archived_utc_ms'] != null) continue;
    // 整组键（两人、种类、方向、时期）完全相同才算已有；同一对人的别的关系照样转
    if (existing.add(k)) out.add(k);
  }
  return out;
}

// ---------------------------------------------------------------- 冻结的切段重定位与输入转换

/// 有效切段下的认人输入。[boundaries]：人工拆合的边界（没有时用模型的切段）。对不上时抛异常，由调用方跳过这张卡。
({List<(int, int)> segments, List<FrozenRef> refs, List<FrozenOccurrence> occurrences}) frozenCardInput(
    String text, Map extract, Map time, List<Map>? boundaries) {
  final modelTexts = [for (final seg in (extract['segments'] as List).cast<Map>()) seg['text'] as String];
  final original = locateSegments(text, modelTexts);
  if (original == null) throw StateError('当前轮次切分与正文不一致');
  if (boundaries == null) {
    return _input(original, modelTexts, extract['people'] as List, extract['events'] as List, extract['milestones'] as List, extract['relations'] as List);
  }

  final texts = [for (final b in boundaries) b['anchor_text'] as String], spans = locateSegments(text, texts);
  if (spans == null ||
      {for (final b in boundaries) b['event_key']}.length != spans.length ||
      [for (final (i, b) in boundaries.indexed) (b['anchor_start'], b['anchor_end']) != spans[i]].contains(true)) {
    throw StateError('人工分段锚点与正文不一致');
  }
  int? destination(int start, int end) {
    final found = [for (var i = 0; i < spans.length; i++) if (spans[i].$1 <= start && end <= spans[i].$2) i];
    return found.length == 1 ? found.single : null;
  }

  Iterable<(int, int)> occurrences(String hay, String needle) sync* {
    for (var n = 1;; n++) {
      final at = locateNth(hay, needle, n);
      if (at == null) return;
      yield at;
    }
  }

  final people = (extract['people'] as List).cast<Map>();
  final oldEvents = {for (final e in (extract['events'] as List).cast<Map>()) e['segment'] as int: e};
  final oldTimes = {for (final t in (time['events'] as List).cast<Map>()) t['segment'] as int: t};
  final mentions = List.generate(spans.length, (_) => <Map>[]);
  final timed = List.generate(spans.length, (_) => <Map>[]);
  for (final MapEntry(key: segment, value: event) in oldEvents.entries) {
    final offset = original[segment].$1;
    for (final m in (event['mentions'] as List).cast<Map>()) {
      final person = people.singleWhere((p) => p['ref'] == m['person']);
      final at = m['spans'] is List
          ? [for (final a in (m['spans'] as List).cast<List>()) (a[0] as int, a[1] as int)]
          : occurrences(modelTexts[segment], person['surface'] as String);
      final moved = <int, List<List<int>>>{}; // 每个位置各自落段
      for (final (a, b) in at) {
        final to = destination(offset + a, offset + b);
        if (to != null) (moved[to] ??= []).add([offset + a - spans[to].$1, offset + b - spans[to].$1]);
      }
      for (final MapEntry(key: to, value: list) in moved.entries) {
        mentions[to].add({...m, 'spans': list});
      }
    }
    for (final t in (oldTimes[segment]!['mentions'] as List).cast<Map>()) {
      final at = t['at'] as List, to = destination(offset + (at[0] as int), offset + (at[1] as int));
      if (to != null) timed[to].add(t);
    }
  }
  final events = [
    for (var i = 0; i < spans.length; i++)
      () {
        final source = original.indexWhere((r) => r.$1 <= spans[i].$1 && spans[i].$1 < r.$2), base = oldEvents[source]!;
        // 完全没动的模型段原样复用（提及保持原来的写法和顺序）
        return spans[i] == original[source] && boundaries[i]['summary'] is! String
            ? {...base, 'segment': i}
            : {...base, 'segment': i, 'mentions': mentions[i]};
      }(),
  ];

  // 大事与关系的当事人落在哪一段：时间目标 → 标题 → 当事人位置的交集；没有唯一结果就丢弃
  final surfaces = {for (final p in people) p['ref']: p['surface'] as String};
  int? factSegment(Map fact, List<String> persons, {String? title, String? ref}) {
    final segment = fact['segment'] as int, offset = original[segment].$1;
    if (ref != null) {
      final targeted = {for (var i = 0; i < timed.length; i++) if (timed[i].any((t) => t['target'] == ref && t['role'] == 'when')) i};
      if (targeted.length == 1) return targeted.single;
    }
    Set<int> positions(String value) => {for (final (a, b) in occurrences(modelTexts[segment], value)) ?destination(offset + a, offset + b)};
    if (title != null) {
      final found = positions(title);
      if (found.length == 1) return found.single;
    }
    Set<int>? common;
    for (final p in persons) {
      final found = positions(surfaces[p]!);
      common = common == null ? found : common.intersection(found);
    }
    return common?.length == 1 ? common!.single : null;
  }

  final milestones = [
    for (final f in (extract['milestones'] as List).cast<Map>())
      if (factSegment(f, (f['persons'] as List).cast<String>(), title: f['title'] as String, ref: f['ref'] as String) case final int to) {...f, 'segment': to},
  ];
  final relations = [
    for (final f in (extract['relations'] as List).cast<Map>())
      if (factSegment(f, [f['a'] as String, f['b'] as String]) case final int to) {...f, 'segment': to},
  ];
  return _input(spans, texts, people, events, milestones, relations);
}

/// 当时的 cardPersonInputFromExtract：提及按段序、段内原顺序；没有位置的旧格式按称呼在段内依次找；事实引用依次取大事的当事人、关系的两端。
({List<(int, int)> segments, List<FrozenRef> refs, List<FrozenOccurrence> occurrences}) _input(
    List<(int, int)> spans, List<String> texts, List people, List events, List milestones, List relations) {
  final refs = <FrozenRef>[
    for (final p in people.cast<Map>()) (ref: p['ref'] as String, surface: p['surface'] as String, descriptor: p['descriptor'] as String),
  ];
  final surfaces = {for (final p in refs) p.ref: p.surface};
  final out = <FrozenOccurrence>[];
  for (final e in events.cast<Map>().toList()..sort((a, b) => (a['segment'] as int).compareTo(b['segment'] as int))) {
    final segment = e['segment'] as int;
    for (final m in (e['mentions'] as List).cast<Map>()) {
      final ref = m['person'];
      if (ref is! String) continue;
      final alias = surfaces[ref], at = <(int, int)>[];
      if (m['spans'] is List) {
        at.addAll([for (final a in (m['spans'] as List).cast<List>()) (a[0] as int, a[1] as int)]);
      } else if (alias != null && alias.isNotEmpty) {
        for (var n = 1;; n++) {
          final a = locateNth(texts[segment], alias, n);
          if (a == null) break;
          at.add(a);
        }
      }
      out.add((ref: ref, origin: 'mention', segment: segment, role: m['role'] as String? ?? 'mentioned', spans: at));
    }
  }
  FrozenOccurrence fact(Object? ref, Map f) => (ref: ref as String, origin: 'fact', segment: f['segment'] as int, role: null, spans: const []);
  for (final f in milestones.cast<Map>()) {
    out.addAll([for (final ref in f['persons'] as List) fact(ref, f)]);
  }
  for (final f in relations.cast<Map>()) {
    out.addAll([fact(f['a'], f), fact(f['b'], f)]);
  }
  return (segments: spans, refs: refs, occurrences: out);
}
