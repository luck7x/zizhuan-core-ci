// AI 人物画像的输入快照（2026-12-14，格式照 lab/person-portrait-exp 实验里验证过的）：这个人出现过的卡片（合并进来的人也算，
// 按时间，卡片用 c01、c02……指代）、TA 在关系网里的位置、用户自己的认识（别名、和"我"的关系、资料、分组、标签、看法，只读参考）、
// 用户在画像里划掉过的结论。指纹不含网络指标（关系强度每天都在衰减，不能因为日子过去就重算）。
import 'dart:convert';

import '../../../base/src/content_hash.dart';
import '../../../base/src/logical_day.dart';
import '../../../infra/src/db/store.dart';
import '../ai/person_network_assets.dart';
import '../network/person_network.dart';
import '../pronouns/pronoun_read.dart' show annotatedCardTexts;
import '../read/current_people.dart';

/// 卡片太多时只放最近的这么多张（一张卡平均一两百字，300 张约几万字，在模型的上下文之内）。
const portraitMaxCards = 300;

class PortraitInput {
  const PortraitInput({required this.personId, required this.name, required this.hash, required this.message, required this.cardIds,
      required this.cardDates, this.said = const {}});
  final String personId, name, hash, message;
  final Map<String, String> cardIds; // c01 → 卡片 id
  final Map<String, String> cardDates; // c01 → 日期（本地算把握度用）
  final Map<String, ({String text, String date})> said; // u1 → 你在聊天里说的（docs/person-views-plan.md §4，可以当依据）
}

/// v24 以前的看法没有时区：按 App 的默认时区显示。
const _legacyTz = 'Asia/Shanghai';

String _wallText(String tz, int utcMs) {
  final w = utcMsToWall(tz, utcMs);
  String two(int x) => x.toString().padLeft(2, '0');
  return '${w.year}-${two(w.month)}-${two(w.day)} ${two(w.hour)}:${two(w.minute)}';
}

const _statuses = {'current': '现在', 'past': '以前', 'unknown': '不确定现在'}, _levels = {'high': '高', 'medium': '中', 'low': '低'};

String _relationName(String kind, bool personIsA, bool directed) => switch (kind) {
      'family' => '家人',
      'partner' => '伴侣',
      'friend' => '朋友',
      'classmate' => '同学',
      'colleague' => '同事',
      'acquaintance' => '认识',
      'teacher_student' => directed ? (personIsA ? '老师' : '学生') : '师生', // a 是老师
      'superior_subordinate' => directed ? (personIsA ? '上级' : '下属') : '上下级', // a 是上级
      _ => '有关系',
    };

/// 读一个人的快照；TA 不在关系网名单里（"我"、已合并）或一张卡都没有时返回 null。[net] 由调用方读一次、一批人共用。
Future<PortraitInput?> readPortraitInput(Store s, String personId, PersonNetwork net) async {
  final name = net.names[personId];
  if (name == null) return null;
  final canon = await canonicalPeople(s);
  final mine = [for (final MapEntry(:key, :value) in canon.entries) if (value == personId) key];
  String ph(int n) => List.filled(n, '?').join(',');
  // TA 的卡片与角色（在场优先）
  final roleOf = <String, String>{}, rowOf = <String, Row>{};
  for (final r in await s.q('SELECT m.card_id, m.role, c.record_date, c.input_utc_ms, c.input_tz, c.content, c.revision FROM $currentPeopleSql '
      'WHERE m.person_id IN (${ph(mine.length)})', mine)) {
    final id = r['card_id'] as String;
    rowOf[id] = r;
    if (roleOf[id] != 'participant') roleOf[id] = r['role'] as String;
  }
  if (rowOf.isEmpty) return null;
  final all = rowOf.values.toList()
    ..sort((x, y) {
      final d = (x['record_date'] as String).compareTo(y['record_date'] as String);
      return d != 0 ? d : (x['input_utc_ms'] as int).compareTo(y['input_utc_ms'] as int);
    });
  final rows = all.length > portraitMaxCards ? all.sublist(all.length - portraitMaxCards) : all, omitted = all.length - rows.length;
  // 同卡的其他人（合并后，不含"我"和 TA 自己）
  final ids = [for (final r in rows) r['card_id'] as String], others = <String, Map<String, String>>{};
  for (final m in await s.q('SELECT m.card_id, m.person_id, m.role FROM $currentPeopleSql WHERE m.person_id IS NOT NULL AND m.card_id IN (${ph(ids.length)}) '
      'ORDER BY m.rowid', ids)) {
    final id = canon[m['person_id'] as String] ?? m['person_id'] as String;
    if (id == personId || !net.names.containsKey(id)) continue;
    final o = others.putIfAbsent(m['card_id'] as String, () => {});
    if (o[id] != 'participant') o[id] = m['role'] as String;
  }
  // 原文带上"他 / 她"的指代标注（docs/person-views-plan.md §3）
  final shown = await annotatedCardTexts(s, {for (final r in rows) r['card_id'] as String: r['content'] as String});
  final width = rows.length >= 100 ? 3 : 2;
  final keyOf = <String, String>{}, cardIds = <String, String>{}, cardDates = <String, String>{};
  final body = ['分析对象：$name', '你写过的、和 $name 有关的卡片（${all.length} 张，按时间${omitted > 0 ? '；更早的 $omitted 张没有放进来' : ''}）：'];
  for (final (i, r) in rows.indexed) {
    final id = r['card_id'] as String, key = 'c${(i + 1).toString().padLeft(width, '0')}';
    keyOf[id] = key;
    cardIds[key] = id;
    cardDates[key] = r['record_date'] as String;
    final w = utcMsToWall(r['input_tz'] as String, r['input_utc_ms'] as int);
    final withWho = [for (final MapEntry(:key, :value) in (others[id] ?? const {}).entries) '${net.names[key]}${value == 'participant' ? '' : '（提到）'}'];
    final text = (shown[id] ?? r['content'] as String).trim();
    body.addAll([
      '[$key] ${r['record_date']} ${w.hour.toString().padLeft(2, '0')}:${w.minute.toString().padLeft(2, '0')}'
          '（$name：${roleOf[id] == 'participant' ? '在场' : '被提到'}${withWho.isEmpty ? '' : '；同卡还有：${withWho.join('、')}'}）',
      text.isEmpty ? '（只有图片）' : text,
    ]);
  }
  // 关系网
  final m = net.metrics(personId)!;
  final userRel = await s.q("SELECT a_person_id, b_person_id, kind, directed, period, label FROM user_relations WHERE state='active' "
      'AND (a_person_id IN (${ph(mine.length)}) OR b_person_id IN (${ph(mine.length)}))', [...mine, ...mine]);
  final selfIds = {for (final r in await s.q('SELECT id FROM people WHERE is_self=1')) r['id'] as String};
  String relText(Row r) {
    final isA = mine.contains(r['a_person_id']);
    final label = (r['label'] as String?)?.trim();
    final n = label != null && label.isNotEmpty ? label : _relationName(r['kind'] as String, isA, r['directed'] == 1);
    return r['period'] == 'past' ? '以前的$n' : n;
  }

  final userBetween = <String, List<String>>{};
  final toMe = <String>[];
  for (final r in userRel) {
    final other = canon[mine.contains(r['a_person_id']) ? r['b_person_id'] : r['a_person_id']] ?? '';
    if (selfIds.contains(other)) {
      toMe.add(relText(r));
    } else if (net.names.containsKey(other)) {
      userBetween.putIfAbsent(other, () => []).add(relText(r));
    }
  }
  String belief(NetworkEdge e) {
    final cards = [for (final c in e.cards) ?keyOf[c]];
    return '核对后：${e.label}（${_statuses[e.status]}，把握${_levels[e.confidence]}${cards.isEmpty ? '' : '，见 ${cards.join('、')}'}）'
        '${e.summary.isEmpty ? '' : '：${e.summary}'}';
  }

  if (net.toMe[personId] case final e? when e.category != 'none') body.add('\n日记里看到的你和 $name 的关系（${belief(e)}）');
  body.add('\n$name 和其他人的关系（来自关系网）：');
  final neighbors = {...m.neighbors, ...userBetween.keys}.toList()..sort((x, y) => net.names[x]!.compareTo(net.names[y]!));
  for (final q in neighbors) {
    final k = pairOf(personId, q), co = net.cooccur[k]?.length ?? 0, both = net.together[k] ?? 0;
    final parts = [
      if (userBetween[q] case final u?) '你标的：${u.join('、')}',
      if (net.between(personId, q) case final e?) belief(e) else '没有核对过的关系',
      '同卡 $co 次${both > 0 ? '（两人都在场 $both 次）' : ''}',
    ];
    body.add('- 与 ${net.names[q]}：${parts.join('；')}');
  }
  if (neighbors.isEmpty) body.add('- 还没有和其他人的记录');
  // 用户自己的认识
  final aliases = [
    for (final r in await s.q('SELECT DISTINCT alias FROM person_aliases WHERE revoked_utc_ms IS NULL AND scope=\'global\' '
        'AND person_id IN (${ph(mine.length)}) ORDER BY created_utc_ms', mine))
      if (r['alias'] != name) r['alias'] as String,
  ];
  final person = (await s.q('SELECT note, met_on FROM people WHERE id=?', [personId])).single;
  final fields = [
    for (final r in await s.q('SELECT label, value FROM person_fields WHERE person_id=? AND revoked_utc_ms IS NULL ORDER BY position, created_utc_ms', [personId]))
      if ((r['value'] as String).trim().isNotEmpty) '${r['label']}：${r['value']}',
  ];
  final groups = [
    for (final r in await s.q('SELECT g.name FROM person_group_members m JOIN person_groups g ON g.id = m.group_id AND g.revoked_utc_ms IS NULL '
        'WHERE m.person_id=? AND m.revoked_utc_ms IS NULL ORDER BY g.position, g.created_utc_ms', [personId]))
      r['name'] as String,
  ];
  final tags = [for (final r in await s.q('SELECT tag FROM person_tags WHERE person_id=? AND revoked_utc_ms IS NULL ORDER BY created_utc_ms', [personId])) r['tag'] as String];
  // 看法（docs/person-views-plan.md §1）：按录入时间，合并进来的人的也算
  final thoughts = [
    for (final r in await s.q('SELECT text, COALESCE(input_utc_ms, created_utc_ms) AS at, input_tz FROM person_notes '
        'WHERE person_id IN (${ph(mine.length)}) AND revoked_utc_ms IS NULL ORDER BY at, created_utc_ms, id', mine))
      '  - ${_wallText(r['input_tz'] as String? ?? _legacyTz, r['at'] as int)}：${(r['text'] as String).trim()}',
  ];
  final own = [
    if (aliases.isNotEmpty) '- 也叫：${aliases.join('、')}',
    if (toMe.isNotEmpty) '- 你和 TA 的关系：${toMe.join('、')}',
    if ((person['met_on'] as String?)?.isNotEmpty ?? false) '- 认识于：${person['met_on']}',
    if ((person['note'] as String?)?.trim().isNotEmpty ?? false) '- 备注：${(person['note'] as String).trim()}',
    if (fields.isNotEmpty) '- 资料：${fields.join('；')}',
    if (groups.isNotEmpty) '- 分组：${groups.join('、')}',
    if (tags.isNotEmpty) '- 你的标签：${tags.join('、')}',
    if (thoughts.isNotEmpty) ...['- 你的看法（按写下的时间，较新的为准）：', ...thoughts],
  ];
  body
    ..add('\n用户自己的认识（只读参考）：')
    ..addAll(own.isEmpty ? ['无'] : own);
  // 和 AI 聊 TA 时记下的（docs/person-views-plan.md §4）：删掉的轮、作废的对话段、去掉的条目不算；清除上下文以后的也算
  final said = <String, ({String text, String date})>{};
  final saidRows = await s.q('SELECT n.text, n.created_utc_ms FROM person_chat_notes n '
      'JOIN person_chat_turns t ON t.id = n.turn_id AND t.revoked_utc_ms IS NULL JOIN person_chats c ON c.id = t.chat_id AND c.revoked_utc_ms IS NULL '
      'WHERE n.person_id IN (${ph(mine.length)}) AND n.revoked_utc_ms IS NULL ORDER BY n.created_utc_ms, n.ordinal, n.id', mine);
  if (saidRows.isNotEmpty) {
    body.add('\n你和 AI 聊 $name 时说的（你亲口说的事实和纠正，比从卡片推断的可靠；可以当依据，用 u1、u2…… 编号）：');
    for (final (i, r) in saidRows.indexed) {
      final date = _wallText(_legacyTz, r['created_utc_ms'] as int).substring(0, 10);
      said['u${i + 1}'] = (text: (r['text'] as String).trim(), date: date);
      body.add('[u${i + 1}] $date ${(r['text'] as String).trim()}');
    }
  }
  final revoked = [for (final r in await s.q('SELECT text FROM portrait_revocations WHERE person_id=? ORDER BY created_utc_ms', [personId])) r['text'] as String];
  if (revoked.isNotEmpty) {
    body
      ..add('\n用户说不对的（不要再写，也不要换个说法再写）：')
      ..addAll([for (final t in revoked) '- $t']);
  }
  final hash = contentHash(jsonEncode([personPortraitPromptVersion, [for (final r in rows) '${r['card_id']}@${r['revision']}'], body]));
  final metrics = [
    '\n网络指标（程序计算）：',
    '- 关系网里直接关联 ${m.degree} 人${m.clustering == null ? '' : '；邻居两两之间相连的比例 ${m.clustering!.toStringAsFixed(2)}'}',
    '- 桥接机会：${m.bridges}（$name 的联系人里有多少对彼此不相连，越多越像连接不同圈子的桥）',
    '- 和你的关系强度：${m.tie.toStringAsFixed(2)}（按出现次数、在场与否、距今时间衰减算；在 ${net.names.length} 人里排第 ${m.tieRank}）',
    '- 出现在 ${m.cards} 张卡里，其中在场 ${m.together} 次；第一次 ${m.first ?? '无'}，最近一次 ${m.last ?? '无'}',
  ];
  // 指标放在关系网之后、用户自己的认识之前（和实验一致）
  final at = body.indexOf('\n用户自己的认识（只读参考）：');
  final message = [...body.sublist(0, at), ...metrics, ...body.sublist(at)].join('\n');
  return PortraitInput(personId: personId, name: name, hash: hash, message: message, cardIds: cardIds, cardDates: cardDates, said: said);
}
