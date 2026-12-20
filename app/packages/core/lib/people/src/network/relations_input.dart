// 按天抽关系证据的输入快照（v2，docs/person-knowledge-plan.md §3）：这一天里认出了已知的人的卡片（人物归到合并后的人，不含"我"、待确认和归档的）；
// 一张卡里只有一个人也算（和"我"之间的证据，"我"记作 ME）。卡片用 c1、c2……，人用人物档案的编号（[readArchive]，这些人一定在档案里）。
// 指纹 = 卡片版本 + 每张卡里的人与角色 + 提示词版本；档案只帮模型判断指代，不进指纹（用户资料变了由按对核对处理）。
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

class RelationsCard {
  const RelationsCard({required this.key, required this.id, required this.revision, required this.time, required this.text, required this.people});
  final String key, id, time, text; // key = c1、c2……
  final int revision;
  final Map<String, String> people; // 人物 id（合并后）→ participant / mentioned
}

class RelationsInput {
  const RelationsInput(this.date, this.hash, this.cards);
  final String date, hash;
  final List<RelationsCard> cards;
  Set<String> get people => {for (final c in cards) ...c.people.keys};

  /// 人物档案 + 日期 + 每张卡（编号、时间、认出的人、原文）。[archive] 要用 include: [people] 读。
  String userMessage(PersonArchive archive) {
    final lines = [archive.text, '', '日期：$date', '卡片：'];
    for (final c in cards) {
      final who = [
        for (final MapEntry(:key, :value) in c.people.entries) '${archive.byId[key]!.key} ${archive.byId[key]!.name}（${value == 'participant' ? '在场' : '提到'}）',
      ].join('、');
      lines.addAll(['[${c.key}] ${c.time}（认出的人：$who）', c.text]);
    }
    return lines.join('\n');
  }
}

/// 读这一天的快照；没有认出已知的人的卡片返回 null。
Future<RelationsInput?> readRelationsInput(Store s, String date) async {
  final rows = await dayCards(s, date);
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
  // 原文带上"他 / 她"的指代标注（docs/person-views-plan.md §3）；有标注的卡把标注后的原文放进指纹，标注变了就重抽（没有标注的日期指纹不变）
  final shown = await annotatedCardTexts(s, {for (final row in rows) if (roles.containsKey(row['id'])) row['id'] as String: row['content'] as String});
  final cards = <RelationsCard>[];
  for (final row in rows) {
    final r = roles[row['id']];
    if (r == null) continue;
    final w = utcMsToWall(row['input_tz'] as String, row['input_utc_ms'] as int);
    cards.add(RelationsCard(key: 'c${cards.length + 1}', id: row['id'] as String, revision: row['revision'] as int,
        time: '${w.hour.toString().padLeft(2, '0')}:${w.minute.toString().padLeft(2, '0')}', text: shown[row['id']] ?? row['content'] as String, people: r));
  }
  if (cards.isEmpty) return null;
  final raw = {for (final row in rows) row['id'] as String: row['content'] as String};
  final hash = contentHash(jsonEncode([
    personRelationsPromptVersion,
    for (final c in cards) [c.id, c.revision, for (final MapEntry(:key, :value) in c.people.entries) '$key=$value', if (c.text != raw[c.id]) c.text],
  ]));
  return RelationsInput(date, hash, cards);
}
