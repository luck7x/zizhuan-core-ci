// 每天读一遍的输入快照（docs/autobiography-plan.md §7.2 N1）：这一天所有有字的卡片（没认出人的也算，"我"自己的事多半写在那里）；
// 每张卡带上认出的人（归到合并后的人，不含"我"、待确认和归档的）。卡片用 c1、c2……，人用人物档案的编号（[readArchive]，这些人一定在档案里）。
// 指纹 = 卡片版本 + 每张卡里的人与角色 + 提示词版本；档案和圈子只帮模型判断指代，不进指纹（用户资料变了由一对一写来龙去脉处理）。
import 'dart:convert';

import '../../../base/src/content_hash.dart';
import '../../../base/src/logical_day.dart';
import '../../../cards/src/day_cards.dart';
import '../../../infra/src/db/store.dart';
import '../ai/person_network_assets.dart';
import '../knowledge/archive.dart';
import '../pronouns/pronoun_read.dart' show annotatedCardTexts;
import '../read/current_people.dart';
import 'person_network.dart' show canonicalPeople;

class NotesCard {
  const NotesCard({required this.key, required this.id, required this.revision, required this.time, required this.text, required this.people});
  final String key, id, time, text; // key = c1、c2……
  final int revision;
  final Map<String, String> people; // 人物 id（合并后）→ participant / mentioned
}

class NotesInput {
  const NotesInput(this.date, this.hash, this.cards);
  final String date, hash;
  final List<NotesCard> cards;
  Set<String> get people => {for (final c in cards) ...c.people.keys};

  /// 人物档案（带圈子）+ 日期 + 每张卡（编号、时间、写了名字的人、原文）。[archive] 要用 include: [people] 读。
  String userMessage(PersonArchive archive) {
    final lines = [archive.fullText, '', '日期：$date', '卡片：'];
    String name(String id) => '${archive.byId[id]!.key} ${archive.byId[id]!.name}';
    for (final (i, c) in cards.indexed) {
      final who = [for (final MapEntry(:key, :value) in c.people.entries) '${name(key)}（${value == 'participant' ? '在场' : '提到'}）'].join('、');
      // "他俩"常指前一张卡里的人：直接写在旁边，不然模型爱拿这张卡里写了名字的人凑
      final before = _plural.hasMatch(c.text) ? cards.take(i).where((x) => x.people.isNotEmpty).lastOrNull : null;
      final notes = [if (who.isNotEmpty) '写了名字的人：$who', if (before != null) '前一张卡说到：${before.people.keys.map(name).join('、')}'];
      lines.addAll(['[${c.key}] ${c.time}${notes.isEmpty ? '' : '（${notes.join('；')}）'}', c.text]);
    }
    return lines.join('\n');
  }
}

final _plural = RegExp('他俩|她俩|他们|她们|俩人|两人|两个人');

/// 读这一天的快照；没有有字的卡片返回 null。
Future<NotesInput?> readNotesInput(Store s, String date) async {
  final rows = [for (final r in await dayCards(s, date)) if ((r['content'] as String).trim().isNotEmpty) r];
  if (rows.isEmpty) return null;
  final canon = await canonicalPeople(s);
  final live = {for (final r in await s.q('SELECT id FROM people WHERE merged_into IS NULL AND is_self = 0 AND archived_utc_ms IS NULL')) r['id'] as String};
  final ids = [for (final r in rows) r['id'] as String];
  final roles = <String, Map<String, String>>{};
  for (final m in await s.q('SELECT m.card_id, m.person_id, m.role FROM $currentPeopleSql WHERE m.person_id IS NOT NULL AND m.card_id IN (${List.filled(ids.length, '?').join(',')}) '
      'ORDER BY c.input_utc_ms, m.rowid', ids)) {
    final id = canon[m['person_id'] as String] ?? m['person_id'] as String;
    if (!live.contains(id)) continue;
    final r = roles.putIfAbsent(m['card_id'] as String, () => {});
    if (r[id] != 'participant') r[id] = m['role'] as String;
  }
  // 原文带上"他 / 她"的指代标注（docs/person-views-plan.md §3）；有标注的卡把标注后的原文放进指纹，标注变了就重读
  final raw = {for (final row in rows) row['id'] as String: row['content'] as String}, shown = await annotatedCardTexts(s, raw);
  final cards = [
    for (final (i, row) in rows.indexed)
      NotesCard(key: 'c${i + 1}', id: row['id'] as String, revision: row['revision'] as int, time: _time(row),
          text: shown[row['id']] ?? row['content'] as String, people: roles[row['id']] ?? const {}),
  ];
  final hash = contentHash(jsonEncode([
    dayNotesPromptVersion,
    for (final c in cards) [c.id, c.revision, for (final MapEntry(:key, :value) in c.people.entries) '$key=$value', if (c.text != raw[c.id]) c.text],
  ]));
  return NotesInput(date, hash, cards);
}

String _time(Row card) {
  final w = utcMsToWall(card['input_tz'] as String, card['input_utc_ms'] as int);
  return '${w.hour.toString().padLeft(2, '0')}:${w.minute.toString().padLeft(2, '0')}';
}
