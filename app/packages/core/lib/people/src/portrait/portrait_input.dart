// AI 人物画像的材料（docs/understand-once-plan.md ③④）：账本上和这个人有关的事（f01、f02……，已经认清了谁做的、怎么知道的、多重要），不再重读原文；
// 加上 TA 和别人的关系、用户自己写的（标签、资料、看法 n1……）、和 AI 聊 TA 时说的（u1……）、用户说不对的、上一版画像、用户的自画像。
// 写多长由程序定（[PortraitLevel]）：两件事以下只列出来，不请求模型；够多才写完整的。
// 指纹不含自画像和上一版（那是拿来参考的，它们变了不用重写）；[PortraitInput.own] 只含用户自己写的那部分，用来判断"用户说了新的"。
import 'dart:convert';

import '../../../base/src/content_hash.dart';
import '../../../base/src/logical_day.dart';
import '../../../infra/src/db/store.dart';
import '../ai/person_network_assets.dart';
import '../commands/person_profiles.dart' show genderLabel, relationLabel;
import '../network/ledger.dart';
import '../network/person_network.dart';
import '../read/current_people.dart';
import '../self/self_read.dart' show readSelfPortrait;

/// 事太多时只放这么多条：先留分量重的，再留最近的（一条约一百多字，在模型的上下文之内）。
const portraitMaxEvents = 200;

/// 写多长：只列出来 / 短版 / 完整版。
enum PortraitLevel { card, short, full }

/// 按和 TA 有关的事：各自的分量（[weights]）、来自几天。两件以下、或者三四件都很轻的，写成画像只会靠编。
PortraitLevel portraitLevelOf(List<int> weights, int days) {
  final sum = weights.fold(0, (a, b) => a + b);
  if (weights.length <= 2 || sum < 9 && !weights.any((w) => w >= heavyWeight)) return PortraitLevel.card;
  return weights.length >= 6 && days >= 3 ? PortraitLevel.full : PortraitLevel.short;
}

/// 用户自己的话：聊天里说的（u1……）或写的看法（n1……，[mine] = true）。
typedef OwnWords = ({String text, String date, bool mine});

class PortraitInput {
  const PortraitInput({required this.personId, required this.name, required this.hash, required this.own, required this.message, required this.level,
      required this.revisions, this.events = const {}, this.words = const {}, this.names = const {}, this.again = false});
  final String personId, name, hash, own, message;
  final PortraitLevel level;
  final Map<String, LedgerEntry> events; // f01 → 账上的那件事
  final Map<String, int> revisions; // 和 TA 有关的全部卡片 → 正文的版本
  final bool again; // 带着上一版画像（更新）；第一次写没有"这次多看出来的"
  final Map<String, OwnWords> words; // u1、n1 → 用户自己的话（可以当依据）
  final Map<String, String> names; // 别的人的名字 → 人物 id（"在别人面前"认人、核对正文里的名字用）
  Set<String> get keys => {...events.keys, ...words.keys};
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
  // TA 出现过的卡片（用来判断该不该更新；还没记账时先给原文）
  List<Row> seenIn;
  final all = {
    for (final r in seenIn = await s.q('SELECT DISTINCT m.card_id, c.revision, c.content, c.record_date, c.input_utc_ms FROM $currentPeopleSql WHERE m.person_id IN (${ph(mine.length)})', mine))
      r['card_id'] as String: r['revision'] as int,
  };
  final ledger = [for (final e in await readLedger(s, person: personId)) if (e.kind != 'relation') e]; // "谁是谁的哥哥"在下面的关系里
  if (all.isEmpty && ledger.isEmpty) return null;
  for (final e in ledger) {
    all.putIfAbsent(e.cardId, () => 0); // 没认出 TA、但事和 TA 有关的卡
  }
  final kept = ledger.length <= portraitMaxEvents
      ? ledger
      : ([...ledger]..sort((x, y) => x.weight != y.weight ? y.weight - x.weight : y.date.compareTo(x.date))).take(portraitMaxEvents).toSet();
  final used = [for (final e in ledger) if (kept.contains(e)) e], width = used.length >= 100 ? 3 : 2, name0 = await ledgerNames(s);
  final events = {for (final (i, e) in used.indexed) 'f${(i + 1).toString().padLeft(width, '0')}': e}, days = {for (final e in ledger) e.date};
  // 写多长只看 TA 真在里面的事；别人的事里提到一句 TA，不能拿来撑一篇
  final called = [name, for (final r in await s.q('SELECT DISTINCT alias FROM person_aliases WHERE revoked_utc_ms IS NULL AND person_id IN (${ph(mine.length)})', mine)) r['alias'] as String];
  final theirs = [for (final e in ledger) if (e.acts(personId, called)) e];
  final level = portraitLevelOf({for (final e in theirs) e.text: e.weight}.values.toList(), {for (final e in theirs) e.date}.length);
  final body = <String>[
    '账（按日期${used.length < ledger.length ? '；分量轻的 ${ledger.length - used.length} 条没有放进来' : ''}）：',
    if (used.isEmpty) ...[
      '（还没有记到和 $name 有关的事${seenIn.isEmpty ? '' : '，先给写到 TA 的原文'}）',
      for (final r in ([...seenIn]..sort((x, y) => (y['input_utc_ms'] as int) - (x['input_utc_ms'] as int))).take(8)) '${r['record_date']} ${r['content']}',
    ],
    for (final MapEntry(:key, :value) in events.entries) ledgerLine(key, value, name0, about: personId),
  ];
  // TA 和别人的关系
  final m = net.metrics(personId)!;
  final genders = {for (final r in await s.q("SELECT person_id, value FROM person_fields WHERE label = '性别'")) r['person_id'] as String: (r['value'] as String).trim()};
  body.add('\n$name 和别人的关系（另一个模型归纳的，可能有错；和账对不上，以账为准）：');
  final neighbors = m.neighbors.toList()..sort((x, y) => net.names[x]!.compareTo(net.names[y]!));
  for (final q in neighbors) {
    final l = net.between(personId, q);
    if (l == null || l.line == PairLine.faint) continue;
    final cards = [for (final MapEntry(:key, :value) in events.entries) if (l.cards.contains(value.cardId) && (value.who.contains(q) || value.to.contains(q))) key];
    body.add('- 和${net.names[q]}${(genders[q] ?? '').isEmpty ? '' : '（${genders[q]}）'}：${[
      if (l.mine.isNotEmpty) '用户标的：${l.mine}',
      if (l.told.isNotEmpty) '${l.told}${l.now.isEmpty ? '' : '（现在${l.now}）'}${cards.isEmpty ? '' : '（见 ${cards.join('、')}）'}。${l.story}',
      if (l.told.isEmpty && l.circle.isNotEmpty) '同在圈子「${l.circle}」，互相是${l.bond}',
    ].join('；')}');
  }
  if (body.last.endsWith('以账为准）：')) body.add('- 还没写到');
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
  final head = [
    '画像对象：$name（${gender.isEmpty ? '性别没填' : gender}），和用户的关系：${relation.isEmpty ? '没填' : relation.join('、')}${groups.isEmpty ? '' : '，圈子：${groups.join('、')}'}',
    '这次写：${level == PortraitLevel.full ? '完整版' : '短版'}',
    '程序数的：账上有 ${ledger.length} 件事和 $name 有关，来自 ${days.length} 天${days.isEmpty ? '' : '，${ledger.first.date} 到 ${ledger.last.date}'}\n',
  ];
  final ownHash = contentHash(jsonEncode([head.first, ...own]));
  final hash = contentHash(jsonEncode([personPortraitPromptVersion, level.name, ownHash, body]));
  // 只供参考、不进指纹的：用户的自画像、上一版画像
  final before = withPrevious ? await _previous(s, personId, events, words, revoked.toSet()) : const <String>[];
  final message = [...head, ...body, ...own, ...await _aboutUser(s, name), ...before].join('\n');
  return PortraitInput(personId: personId, name: name, hash: hash, own: ownHash, message: message, level: level, again: before.isNotEmpty, events: level == PortraitLevel.card && theirs.isNotEmpty ? {for (final MapEntry(:key, :value) in events.entries) if (theirs.contains(value)) key: value} : events,
      revisions: all, words: words, names: {for (final MapEntry(:key, :value) in net.names.entries) if (key != personId) value: key});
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

/// 上一版画像（同一种写法的才带；划掉的不带），依据换回这次的编号（那张卡上的、涉及 TA 的事）。
Future<List<String>> _previous(Store s, String personId, Map<String, LedgerEntry> events, Map<String, OwnWords> words, Set<String> revoked) async {
  final row = (await s.q('SELECT portrait_json FROM person_portraits WHERE person_id=? AND prompt_version=?', [personId, personPortraitPromptVersion])).firstOrNull;
  final last = row == null ? null : jsonDecode(row['portrait_json'] as String) as Map;
  if (last == null || last['level'] == PortraitLevel.card.name) return const [];
  final had = {for (final x in last['events'] as List? ?? const []) '$x'}, fresh = [for (final MapEntry(:key, :value) in events.entries) if (!had.contains(value.text)) key];
  // 依据的卡片上有新记的、改过的事：那一段不带，免得账改对了、旧句子还被抄下来
  final redone = {for (final e in events.values) if (!had.contains(e.text)) e.cardId};
  Object? back(Object? v) => switch (v) {
        final Map m when m['text'] is String && revoked.contains(m['text']) => null,
        final Map m when m['text'] is String && m['cards'] is List && (m['cards'] as List).any(redone.contains) => null,
        final Map m => {
            for (final MapEntry(:key, :value) in m.entries)
              if (!const {'v', 'level', 'own', 'seen', 'changed', 'cards', 'said', 'events'}.contains(key)) key as String: back(value),
            if (m['cards'] is List)
              'from': [
                for (final MapEntry(:key, :value) in events.entries) if ((m['cards'] as List).contains(value.cardId)) key,
                for (final w in (m['said'] as List?) ?? const []) ...[for (final e in words.entries) if (w is Map && e.value.text == w['text']) e.key].take(1),
              ],
          },
        final List l => [for (final x in l) ?back(x)],
        _ => v,
      };
  return ['\n这次新增或改过的事：${fresh.isEmpty ? '没有' : fresh.join('、')}', '上一版画像：', jsonEncode(back(last))];
}
