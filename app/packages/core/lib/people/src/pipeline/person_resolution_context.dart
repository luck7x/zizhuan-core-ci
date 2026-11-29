import 'dart:convert';

import '../ai/person_decider.dart';
import '../../../base/src/content_hash.dart';
import '../domain/generic_terms.dart';
import '../domain/identity.dart';
import '../../../infra/src/db/store.dart';

class PersonResolutionContext {
  PersonResolutionContext(this.pending, this.card, this.question, this.hash);
  final Row pending, card;
  final PersonQuestion question;
  final String hash;
  String get pendingKey => question.pendingKey;
  String get runId => card['current_run_id'] as String;
}

const _surnames =
    '赵钱孙李周吴郑王冯陈褚卫蒋沈韩杨朱秦尤许何吕施张孔曹严华金魏陶姜戚谢邹喻柏水窦章云苏潘葛范彭郎鲁韦昌马苗凤花方俞任袁柳史唐费薛雷贺倪汤滕殷罗毕郝邬安常乐于傅皮卞齐康伍余元卜顾孟平黄和穆萧尹姚邵汪祁毛禹狄米贝明臧计伏成戴宋茅庞熊纪舒屈项祝董梁杜阮蓝闵席季麻强贾路娄江童颜郭梅林钟徐邱高夏蔡田樊胡凌霍虞万卢莫房解应宗丁宣邓单杭洪包左石崔程裴陆荣翁荀甄曲封段富巫乌焦巴弓牧隗山谷车侯全班秋仲伊宫宁仇栾甘厉戎祖武符刘景詹龙叶幸司黎韶印宿白蒲邰从索赖卓屠蒙乔阴郁胥苍闻翟谭贡劳姬申扶堵冉宰桑桂牛寿通边扈燕冀浦尚农温庄晏柴瞿阎慕连茹习艾容向古易廖耿满匡文寇广阙东殴殳沃利蔚越夔隆师巩厍聂晁勾敖冷辛阚那简饶空曾毋沙乜养鞠须丰巢关蒯相查后荆红游竺权逯盖益桓公';
String? _surname(String name) {
  for (final prefix in [
    '欧阳',
    '司马',
    '诸葛',
    '上官',
    '司徒',
    '夏侯',
    '公孙',
    '慕容',
    '令狐',
    '尉迟',
    '长孙',
    '宇文',
    '皇甫',
    '南宫',
  ]) {
    if (name.startsWith(prefix)) return prefix;
  }
  final chars = name.runes.map(String.fromCharCode).toList();
  if (chars.isEmpty) return null;
  if (_surnames.contains(chars.first)) return chars.first;
  if (chars.length > 1 &&
      const {'小', '老', '阿'}.contains(chars.first) &&
      _surnames.contains(chars[1])) {
    return chars[1];
  }
  return null;
}

Future<PersonResolutionContext?> readPersonResolutionContext(
  Store s,
  String pendingKey,
) async {
  final rows = await s.q(
    "SELECT p.* FROM pending_confirmations p JOIN cards c ON c.id=p.card_id JOIN analysis_runs r ON r.id=c.current_run_id "
    "WHERE p.dedupe_key=? AND p.kind IN ('new_person','person_choice') AND p.state='open' AND c.deleted_utc_ms IS NULL "
    'AND p.card_revision=c.revision AND p.generation=c.analysis_generation AND r.card_revision=c.revision',
    ['person:$pendingKey'],
  );
  if (rows.isEmpty) return null;
  final pending = rows.single,
      card = (await s.q('SELECT * FROM cards WHERE id=?', [
        pending['card_id'],
      ])).single;
  final payload = jsonDecode(pending['payload_json'] as String) as Map;
  final alias = payload['alias'] as String,
      norm = normalizePersonText(alias),
      descriptor = payload['descriptor'] as String;
  if ((await s.q(
    "SELECT 1 FROM card_person_overrides WHERE card_id=? AND target_kind='person_binding' AND target_signature=? "
    "AND operation='set' AND revoked_utc_ms IS NULL AND remap_state IN ('ok','remapped')",
    [card['id'], 'pending:$pendingKey'],
  )).isNotEmpty) {
    return null;
  }
  if ((await s.q(
    "SELECT 1 FROM rejection_rules WHERE kind='not_a_person' AND rule_key=? AND revoked_utc_ms IS NULL",
    [norm],
  )).isNotEmpty) {
    return null;
  }
  final contextPeople = (await s.q(
    'SELECT DISTINCT m.person_id FROM mentions m JOIN events e ON e.event_key=m.event_key '
    'WHERE e.card_id=? AND e.source_revision=? AND m.person_id IS NOT NULL AND e.event_key IN '
    '(SELECT event_key FROM mentions WHERE pending_person_key=?)',
    [card['id'], card['revision'], pendingKey],
  )).map((m) => m['person_id'] as String).toSet();
  final aliases = <String, List<String>>{};
  for (final a in await s.q(
    'SELECT person_id,alias,scope,context_person_id FROM person_aliases WHERE revoked_utc_ms IS NULL ORDER BY alias_norm,id',
  )) {
    if (a['scope'] == 'with_context' &&
        !contextPeople.contains(a['context_person_id'])) {
      continue;
    }
    (aliases[a['person_id'] as String] ??= []).add(a['alias'] as String);
  }
  final recent = <String, Row>{};
  for (final r in await s.q(
    'SELECT m.person_id,COUNT(DISTINCT c.id) AS n,MAX(c.input_utc_ms) AS at FROM mentions m JOIN events e ON e.event_key=m.event_key '
    'JOIN cards c ON c.id=e.card_id WHERE m.person_id IS NOT NULL AND c.deleted_utc_ms IS NULL AND e.source_revision=c.revision '
    'AND e.source_run_id=c.current_run_id AND c.input_utc_ms>=? GROUP BY m.person_id',
    [s.now - const Duration(days: 90).inMilliseconds],
  )) {
    recent[r['person_id'] as String] = r;
  }
  final cooccurrence = <String, int>{};
  if (contextPeople.isNotEmpty) {
    final marks = List.filled(contextPeople.length, '?').join(',');
    for (final r in await s.q(
      'SELECT m.person_id,COUNT(DISTINCT e.event_key) AS n FROM mentions m JOIN mentions x ON x.event_key=m.event_key '
      'JOIN events e ON e.event_key=m.event_key JOIN cards c ON c.id=e.card_id WHERE x.person_id IN ($marks) '
      'AND c.deleted_utc_ms IS NULL AND e.source_revision=c.revision AND e.source_run_id=c.current_run_id '
      'AND m.person_id IS NOT NULL GROUP BY m.person_id',
      [...contextPeople],
    )) {
      cooccurrence[r['person_id'] as String] = r['n'] as int;
    }
  }
  final ranked = <({int tier, int score, int at, PersonCandidate candidate})>[];
  var exact = 0, contained = false;
  for (final p in await s.q(
    'SELECT id,display_name FROM people WHERE is_self=0 AND archived_utc_ms IS NULL AND merged_into IS NULL AND confirmed_utc_ms IS NOT NULL ORDER BY id',
  )) {
    final id = p['id'] as String,
        name = p['display_name'] as String,
        names = [
          normalizePersonText(name),
          for (final a in aliases[id] ?? []) normalizePersonText(a),
        ];
    final same = names.contains(norm);
    // 单独一个姓不是“名字互相包含”的身份证据。
    final partial = names.any(
      (n) =>
          n != norm &&
          norm.isNotEmpty &&
          n.isNotEmpty &&
          (n.contains(norm) || norm.contains(n)) &&
          norm != _surname(n) &&
          n != _surname(norm),
    );
    if (same) exact++;
    if (partial || same) contained = true;
    final sharedSurname =
        _surname(norm) != null &&
        _surname(norm) == _surname(normalizePersonText(name));
    final common = cooccurrence[id] ?? 0, seen = recent[id];
    final tier = same
        ? 0
        : partial
        ? 1
        : sharedSurname && common > 0
        ? 2
        : seen != null
        ? 3
        : 4;
    if (tier == 4) continue;
    ranked.add((
      tier: tier,
      score: common + (seen?['n'] as int? ?? 0),
      at: seen?['at'] as int? ?? 0,
      candidate: (
        id: id,
        name: name,
        aliases: aliases[id] ?? [],
        evidence: common > 0
            ? 'Shared events with ${contextPeople.length} people in this sentence: $common.'
            : seen == null
            ? 'Name or alias match only.'
            : 'Recent shared records: ${seen['n']}.',
      ),
    ));
  }
  if (!isGenericPersonTerm(alias) &&
      !contained &&
      exact < 2 &&
      pending['kind'] != 'person_choice') {
    return null;
  }
  ranked.sort((a, b) {
    var order = a.tier.compareTo(b.tier);
    if (order == 0) order = b.score.compareTo(a.score);
    if (order == 0) order = b.at.compareTo(a.at);
    return order != 0 ? order : a.candidate.id.compareTo(b.candidate.id);
  });
  final candidates = ranked.take(5).map((r) => r.candidate).toList();
  final segments =
      (payload['segment_texts'] as List? ?? [payload['segment_text']])
          .cast<String>();
  // 题面只取实际含称呼的句子，保留分句标点，不把整张卡的其它事项混入。
  final sentences = <String>{};
  for (final segment in segments) {
    for (final match in RegExp(r'[^。！？!?\n]+[。！？!?\n]?').allMatches(segment)) {
      if (match[0]!.contains(alias)) sentences.add(match[0]!);
    }
  }
  final history = await s.q(
    "SELECT id,kind,undone_utc_ms FROM command_log WHERE card_id=? OR (kind='confirmPerson' AND json_valid(args_json) AND json_extract(args_json,'\$.aliasNorm')=?) ORDER BY rowid",
    [card['id'], norm],
  );
  final question = (
    pendingKey: pendingKey,
    surface: alias,
    descriptor: descriptor,
    sentences: sentences.toList(),
    candidates: candidates,
  );
  final hash = contentHash(
    jsonEncode([
      personResolutionVersion,
      alias,
      descriptor,
      sentences.toList(),
      [
        for (final c in candidates) [c.id, c.name, c.aliases, c.evidence],
      ],
      history,
    ]),
  );
  return PersonResolutionContext(pending, card, question, hash);
}

Future<Row?> validPersonResolutionSuggestion(Store s, String pendingKey) async {
  final context = await readPersonResolutionContext(s, pendingKey);
  if (context == null) return null;
  final rows = await s.q(
    'SELECT * FROM person_resolution_suggestions WHERE pending_key=? AND context_hash=? ORDER BY created_utc_ms DESC,rowid DESC LIMIT 1',
    [pendingKey, context.hash],
  );
  return rows.firstOrNull;
}

Future<Map<String, ({String kind, String? personId, double p})>>
readPersonResolutionHints(Store s, {Iterable<String>? pendingKeys}) =>
    s.tx(() async {
      final keys =
          pendingKeys?.toSet() ??
          (await s.q(
            "SELECT dedupe_key FROM pending_confirmations WHERE kind IN ('new_person','person_choice') AND state='open'",
          )).map((p) => (p['dedupe_key'] as String).substring(7)).toSet();
      final result = <String, ({String kind, String? personId, double p})>{};
      for (final key in keys) {
        final row = await validPersonResolutionSuggestion(s, key);
        if (row != null) {
          result[key] = (
            kind: row['kind'] as String,
            personId: row['person_id'] as String?,
            p: (row['p'] as num).toDouble(),
          );
        }
      }
      return result;
    });
