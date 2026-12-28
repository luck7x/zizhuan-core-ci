// AI 人物画像的输入快照（2026-12-14；v3 见 docs/autobiography-plan.md §5、§7.3 A）：这个人出现过的卡片（合并进来的人也算，按时间，用 c01、c02……指代）、
// 程序数的几个数、TA 和别人的关系、用户自己写的（标签、资料、看法 n1……）、和 AI 聊 TA 时说的（u1……）、用户说不对的、上一版画像、用户的自画像。
// 指纹不含自画像和上一版（那是拿来参考的，它们变了不用重写）；[PortraitInput.own] 只含用户自己写的那部分，用来判断"用户说了新的"。
import 'dart:convert';

import '../../../base/src/content_hash.dart';
import '../../../base/src/logical_day.dart';
import '../../../infra/src/db/store.dart';
import '../ai/person_network_assets.dart';
import '../commands/person_profiles.dart' show genderLabel, relationLabel;
import '../network/person_network.dart';
import '../pronouns/pronoun_read.dart' show annotatedCardTexts;
import '../read/current_people.dart';
import '../self/self_read.dart' show readSelfPortrait;

/// 卡片太多时只放最近的这么多张（一张卡平均一两百字，300 张约几万字，在模型的上下文之内）。
const portraitMaxCards = 300;

/// 用户自己的话：聊天里说的（u1……）或写的看法（n1……，[mine] = true）。
typedef OwnWords = ({String text, String date, bool mine});

class PortraitInput {
  const PortraitInput({required this.personId, required this.name, required this.hash, required this.own, required this.message, required this.cardIds,
      required this.revisions, this.words = const {}, this.names = const {}, this.again = false});
  final String personId, name, hash, own, message;
  final Map<String, String> cardIds; // c01 → 卡片 id
  final Map<String, int> revisions; // 和 TA 有关的全部卡片（没放进来的更早的也算）→ 正文的版本
  final bool again; // 带着上一版画像（更新）；第一次写没有"这次多看出来的"
  final Map<String, OwnWords> words; // u1、n1 → 用户自己的话（可以当依据）
  final Map<String, String> names; // 别的人的名字 → 人物 id（"在别人面前"认人用）
  Set<String> get keys => {...cardIds.keys, ...words.keys};
}

/// v24 以前的看法没有时区：按 App 的默认时区显示。
const _legacyTz = 'Asia/Shanghai';

String _wallText(String tz, int utcMs) {
  final w = utcMsToWall(tz, utcMs);
  String two(int x) => x.toString().padLeft(2, '0');
  return '${w.year}-${two(w.month)}-${two(w.day)} ${two(w.hour)}:${two(w.minute)}';
}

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
/// [withPrevious]：带上一版画像（重写时用；聊天另外给现在的画像）。
Future<PortraitInput?> readPortraitInput(Store s, String personId, PersonNetwork net, {bool withPrevious = true}) async {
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
  final keyOf = <String, String>{}, cardIds = <String, String>{};
  final body = <String>['日记里写到 $name 的卡片（按时间${omitted > 0 ? '；更早的 $omitted 张没有放进来' : ''}）：'];
  var late = 0;
  for (final (i, r) in rows.indexed) {
    final id = r['card_id'] as String, key = 'c${(i + 1).toString().padLeft(width, '0')}';
    keyOf[id] = key;
    cardIds[key] = id;
    final w = utcMsToWall(r['input_tz'] as String, r['input_utc_ms'] as int);
    if (w.hour >= 22 || w.hour < 5) late++;
    final withWho = [for (final MapEntry(:key, :value) in (others[id] ?? const {}).entries) '${net.names[key]}${value == 'participant' ? '' : '（提到）'}'];
    final text = (shown[id] ?? r['content'] as String).trim();
    body.addAll([
      '[$key] ${r['record_date']} ${w.hour.toString().padLeft(2, '0')}:${w.minute.toString().padLeft(2, '0')}'
          '（$name：${roleOf[id] == 'participant' ? '在场' : '被提到'}${withWho.isEmpty ? '' : '；同卡还有：${withWho.join('、')}'}）',
      text.isEmpty ? '（只有图片）' : text,
    ]);
  }
  // TA 和别人的关系
  final m = net.metrics(personId)!;
  final genders = {for (final r in await s.q("SELECT person_id, value FROM person_fields WHERE label = '性别'")) r['person_id'] as String: (r['value'] as String).trim()};
  body.add('\n$name 和别人的关系（另一个模型从日记里归纳的，可能有错；和卡片对不上，以卡片为准）：');
  final neighbors = m.neighbors.toList()..sort((x, y) => net.names[x]!.compareTo(net.names[y]!));
  for (final q in neighbors) {
    final l = net.between(personId, q);
    if (l == null || l.line == PairLine.faint) continue;
    final cards = [for (final c in l.cards) ?keyOf[c]];
    body.add('- 和${net.names[q]}${(genders[q] ?? '').isEmpty ? '' : '（${genders[q]}）'}：${[
      if (l.mine.isNotEmpty) '用户标的：${l.mine}',
      if (l.told.isNotEmpty) '${l.told}${l.now.isEmpty ? '' : '（现在${l.now}）'}${cards.isEmpty ? '' : '（见 ${cards.join('、')}）'}。${l.story}',
      if (l.told.isEmpty && l.circle.isNotEmpty) '同在圈子「${l.circle}」，互相是${l.bond}',
    ].join('；')}');
  }
  if (body.last.endsWith('以卡片为准）：')) body.add('- 还没写到');
  // 用户自己写的
  final userRel = await s.q("SELECT a_person_id, b_person_id, kind, directed, period, label FROM user_relations WHERE state='active' "
      'AND (a_person_id IN (${ph(mine.length)}) OR b_person_id IN (${ph(mine.length)}))', [...mine, ...mine]);
  final selfId = (await s.q('SELECT id FROM people WHERE is_self=1')).firstOrNull?['id'] as String?;
  String relText(Row r) {
    final label = (r['label'] as String?)?.trim();
    final n = label != null && label.isNotEmpty ? label : _relationName(r['kind'] as String, mine.contains(r['a_person_id']), r['directed'] == 1);
    return r['period'] == 'past' ? '以前的$n' : n;
  }

  final person = (await s.q('SELECT note, met_on FROM people WHERE id=?', [personId])).single;
  final fields = <String, String>{}; // 同一个标签有几个值的写在一起："对象、同门"
  for (final r in await s.q('SELECT label, value FROM person_fields WHERE person_id=? AND revoked_utc_ms IS NULL ORDER BY position, created_utc_ms', [personId])) {
    final label = r['label'] as String, value = (r['value'] as String).trim();
    if (value.isNotEmpty) fields.update(label, (v) => '$v、$value', ifAbsent: () => value);
  }
  final gender = fields.remove(genderLabel) ?? '', relation = [
    ?fields.remove(relationLabel),
    for (final r in userRel)
      if ((canon[mine.contains(r['a_person_id']) ? r['b_person_id'] : r['a_person_id']]) == selfId && selfId != null) relText(r),
  ];
  final aliases = [
    for (final r in await s.q('SELECT DISTINCT alias FROM person_aliases WHERE revoked_utc_ms IS NULL AND scope=\'global\' '
        'AND person_id IN (${ph(mine.length)}) ORDER BY created_utc_ms', mine))
      if (r['alias'] != name) r['alias'] as String,
  ];
  final groups = [
    for (final r in await s.q('SELECT g.name FROM person_group_members m JOIN person_groups g ON g.id = m.group_id AND g.revoked_utc_ms IS NULL '
        'WHERE m.person_id=? AND m.revoked_utc_ms IS NULL ORDER BY g.position, g.created_utc_ms', [personId]))
      r['name'] as String,
  ];
  final tags = [for (final r in await s.q('SELECT tag FROM person_tags WHERE person_id=? AND revoked_utc_ms IS NULL ORDER BY created_utc_ms', [personId])) r['tag'] as String];
  final words = <String, OwnWords>{};
  // 看法（docs/person-views-plan.md §1）：按录入时间，合并进来的人的也算
  final thoughts = <String>[];
  for (final (i, r) in (await s.q('SELECT text, COALESCE(input_utc_ms, created_utc_ms) AS at, input_tz FROM person_notes '
      'WHERE person_id IN (${ph(mine.length)}) AND revoked_utc_ms IS NULL ORDER BY at, created_utc_ms, id', mine)).indexed) {
    final when = _wallText(r['input_tz'] as String? ?? _legacyTz, r['at'] as int), text = (r['text'] as String).trim();
    words['n${i + 1}'] = (text: text, date: when.substring(0, 10), mine: true);
    thoughts.add('[n${i + 1}] $when 写：$text');
  }
  // 和 AI 聊 TA 时记下的（docs/person-views-plan.md §4）：删掉的轮、作废的对话段、去掉的条目不算；清除上下文以后的也算
  final said = <String>[];
  for (final (i, r) in (await s.q('SELECT n.text, n.created_utc_ms FROM person_chat_notes n '
      'JOIN person_chat_turns t ON t.id = n.turn_id AND t.revoked_utc_ms IS NULL JOIN person_chats c ON c.id = t.chat_id AND c.revoked_utc_ms IS NULL '
      'WHERE n.person_id IN (${ph(mine.length)}) AND n.revoked_utc_ms IS NULL ORDER BY n.created_utc_ms, n.ordinal, n.id', mine)).indexed) {
    final date = _wallText(_legacyTz, r['created_utc_ms'] as int).substring(0, 10), text = (r['text'] as String).trim();
    words['u${i + 1}'] = (text: text, date: date, mine: false);
    said.add('[u${i + 1}] $date $text');
  }
  final revoked = [for (final r in await s.q('SELECT text FROM portrait_revocations WHERE person_id=? ORDER BY created_utc_ms', [personId])) r['text'] as String];
  final own = [
    '\n用户自己写的：',
    '- 标签：${tags.isEmpty ? '没写' : tags.join('、')}',
    if (aliases.isNotEmpty) '- 也叫：${aliases.join('、')}',
    if ((person['met_on'] as String?)?.isNotEmpty ?? false) '- 认识于：${person['met_on']}',
    if ((person['note'] as String?)?.trim().isNotEmpty ?? false) '- 备注：${(person['note'] as String).trim()}',
    if (fields.isNotEmpty) '- 资料：${[for (final f in fields.entries) '${f.key}：${f.value}'].join('；')}',
    if (thoughts.isEmpty) '- 看法：没写' else ...['看法（按写下的时间，前后变了的以较新的为准）：', ...thoughts],
    if (said.isNotEmpty) ...['\n用户和 AI 聊 $name 时说的（亲口说的事实和纠正）：', ...said],
    if (revoked.isNotEmpty) ...['\n用户说不对的（不要再写，也不要换个说法再写）：', for (final t in revoked) '- $t'],
  ];
  final seen = <String, int>{};
  for (final o in others.values) {
    for (final id in o.keys) {
      seen[id] = (seen[id] ?? 0) + 1;
    }
  }
  final often = (seen.entries.toList()..sort((x, y) => y.value != x.value ? y.value.compareTo(x.value) : net.names[x.key]!.compareTo(net.names[y.key]!))).take(5);
  final head = [
    '画像对象：$name（${gender.isEmpty ? '性别没填' : gender}），和用户的关系：${relation.isEmpty ? '没填' : relation.join('、')}${groups.isEmpty ? '' : '，圈子：${groups.join('、')}'}',
    '程序数的：出现在 ${all.length} 张卡片里（在场 ${m.together} 张），第一次 ${all.first['record_date']}，最近 ${all.last['record_date']}；放进来的里有 $late 张是夜里十点以后写的'
        '${often.isEmpty ? '' : '；常同时出现的人：${[for (final e in often) '${net.names[e.key]} ${e.value} 次'].join('、')}'}\n',
  ];
  final ownHash = contentHash(jsonEncode([head.first, ...own]));
  final hash = contentHash(jsonEncode([personPortraitPromptVersion, [for (final r in rows) '${r['card_id']}@${r['revision']}'], ownHash, body]));
  // 只供参考、不进指纹的：用户的自画像、上一版画像
  final before = withPrevious ? await _previous(s, personId, keyOf, words, revoked.toSet()) : const <String>[];
  final message = [...head, ...body, ...own, ...await _aboutUser(s, name), ...before].join('\n');
  return PortraitInput(personId: personId, name: name, hash: hash, own: ownHash, message: message, again: before.isNotEmpty, cardIds: cardIds,
      revisions: {for (final r in all) r['card_id'] as String: r['revision'] as int}, words: words, names: {for (final MapEntry(:key, :value) in net.names.entries) if (key != personId) value: key});
}

/// 用户是什么样的人（自画像里的做派、在意的、和 TA 在一起时的样子）：帮模型想"他为什么会这样看这个人"。
Future<List<String>> _aboutUser(Store s, String name) async {
  final self = await readSelfPortrait(s);
  if (self == null) return const ['\n关于用户自己：还没有自画像，从这些卡片和看法里用户自己的话和反应来判断。'];
  return [
    '\n关于用户自己（用来理解他为什么会这样看人）：',
    for (final t in self.traits) '- ${t.title}：${t.text}',
    for (final w in self.withPeople) if (w.title == name) '- 和$name在一起时：${w.text}',
  ];
}

/// 上一版画像（v3 的才带；划掉的不带），卡片换回这次的编号。
Future<List<String>> _previous(Store s, String personId, Map<String, String> keyOf, Map<String, OwnWords> words, Set<String> revoked) async {
  final row = (await s.q('SELECT portrait_json, card_ids_json FROM person_portraits WHERE person_id=? AND prompt_version=?', [personId, personPortraitPromptVersion])).firstOrNull;
  if (row == null) return const [];
  final had = (jsonDecode(row['card_ids_json'] as String) as List).cast<String>().toSet(), fresh = [for (final MapEntry(:key, :value) in keyOf.entries) if (!had.contains(key)) value];
  Object? back(Object? v) => switch (v) {
        final Map m when m['text'] is String && revoked.contains(m['text']) => null,
        final Map m => {
            for (final MapEntry(:key, :value) in m.entries)
              if (!const {'v', 'own', 'seen', 'changed', 'cards', 'said'}.contains(key)) key as String: back(value),
            if (m['cards'] is List)
              'from': [
                for (final c in m['cards'] as List) ?keyOf[c],
                for (final w in (m['said'] as List?) ?? const []) ...[for (final e in words.entries) if (w is Map && e.value.text == w['text']) e.key].take(1),
              ],
          },
        final List l => [for (final x in l) ?back(x)],
        _ => v,
      };
  return [
    '\n这次新增的卡片：${fresh.isEmpty ? '没有' : fresh.join('、')}',
    '上一版画像：',
    jsonEncode(back(jsonDecode(row['portrait_json'] as String))),
  ];
}
