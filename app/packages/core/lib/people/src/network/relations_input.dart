// 按天抽人际关系的输入快照（2026-12-14）：这一天里认出了两个以上人物的卡片（人物归到合并后的人，不含"我"和待确认的），
// 人物用 P1、P2……、卡片用 c1、c2……指代。指纹 = 卡片版本 + 每张卡里的人与角色 + 提示词版本；内容没变就不重抽。
import 'dart:convert';

import '../../../base/src/content_hash.dart';
import '../../../base/src/logical_day.dart';
import '../../../cards/src/day_cards.dart';
import '../../../infra/src/db/store.dart';
import '../ai/person_network_assets.dart';
import '../read/current_people.dart';
import 'person_network.dart' show canonicalPeople;

class RelationsCard {
  const RelationsCard({required this.key, required this.id, required this.revision, required this.time, required this.text, required this.people});
  final String key, id, time, text; // key = c1、c2……
  final int revision;
  final Map<String, String> people; // P 编号 → participant / mentioned
}

class RelationsInput {
  const RelationsInput(this.date, this.hash, this.cards, this.persons);
  final String date, hash;
  final List<RelationsCard> cards;
  final Map<String, ({String id, String name})> persons; // P 编号 → 人物

  String userMessage() {
    final lines = ['日期：$date', '人物名单：', for (final MapEntry(:key, :value) in persons.entries) '$key ${value.name}', '卡片：'];
    for (final c in cards) {
      final who = [for (final MapEntry(:key, :value) in c.people.entries) '$key ${persons[key]!.name}（${value == 'participant' ? '在场' : '提到'}）'].join('、');
      lines.addAll(['[${c.key}] ${c.time}（$who）', c.text]);
    }
    return lines.join('\n');
  }
}

/// 读这一天的快照；没有两人以上的卡片返回 null。
Future<RelationsInput?> readRelationsInput(Store s, String date) async {
  final rows = await dayCards(s, date);
  if (rows.isEmpty) return null;
  final canon = await canonicalPeople(s);
  final names = {for (final r in await s.q('SELECT id, display_name FROM people WHERE merged_into IS NULL AND is_self = 0')) r['id'] as String: r['display_name'] as String};
  final ids = [for (final r in rows) r['id'] as String];
  final roles = <String, Map<String, String>>{};
  for (final m in await s.q('SELECT m.card_id, m.person_id, m.role FROM $currentPeopleSql WHERE m.person_id IS NOT NULL AND m.card_id IN (${List.filled(ids.length, '?').join(',')}) '
      'ORDER BY c.input_utc_ms, m.rowid', ids)) {
    final id = canon[m['person_id'] as String] ?? m['person_id'] as String;
    if (!names.containsKey(id)) continue;
    final r = roles.putIfAbsent(m['card_id'] as String, () => {});
    if (r[id] != 'participant') r[id] = m['role'] as String;
  }
  final keyOf = <String, String>{}, persons = <String, ({String id, String name})>{}, cards = <RelationsCard>[];
  for (final row in rows) {
    final r = roles[row['id']];
    if (r == null || r.length < 2) continue;
    for (final id in r.keys) {
      keyOf.putIfAbsent(id, () {
        final k = 'P${keyOf.length + 1}';
        persons[k] = (id: id, name: names[id]!);
        return k;
      });
    }
    final w = utcMsToWall(row['input_tz'] as String, row['input_utc_ms'] as int);
    cards.add(RelationsCard(key: 'c${cards.length + 1}', id: row['id'] as String, revision: row['revision'] as int,
        time: '${w.hour.toString().padLeft(2, '0')}:${w.minute.toString().padLeft(2, '0')}', text: row['content'] as String,
        people: {for (final MapEntry(:key, :value) in r.entries) keyOf[key]!: value}));
  }
  if (cards.isEmpty) return null;
  final hash = contentHash(jsonEncode([
    personRelationsPromptVersion,
    for (final c in cards) [c.id, c.revision, for (final MapEntry(:key, :value) in c.people.entries) '${persons[key]!.id}=$value'],
  ]));
  return RelationsInput(date, hash, cards, persons);
}
