// "他 / 她和资料线索"一天的输入快照（docs/person-views-plan.md §3，实验 lab/pronoun-exp）：这一天有代词或认出了人的卡片，
// 每张带认出的人（档案里的人用编号，待确认的新人物用写法）。人物档案帮模型按性别和关系判断指谁。
// 指纹 = 提示词版本 + 卡片版本 + 每张卡里的人 + 这些人在档案里的那一行（性别、和你的关系变了要重看）。
import 'dart:convert';

import '../../../base/src/content_hash.dart';
import '../../../base/src/logical_day.dart';
import '../../../cards/src/day_cards.dart';
import '../../../infra/src/db/store.dart';
import '../ai/person_network_assets.dart';
import '../domain/pronouns.dart';
import '../knowledge/archive.dart';
import '../network/person_network.dart' show canonicalPeople;
import '../read/current_people.dart';

class PronounCard {
  const PronounCard({required this.key, required this.id, required this.revision, required this.time, required this.text, required this.surfaces});
  final String key, id, time, text; // key = c1、c2……
  final int revision;

  /// 这张卡里认出的写法 → 人物 id（合并后）；待确认的新人物是 null。
  final Map<String, String?> surfaces;
}

final _shown = RegExp(r'[他她](?=[们俩]?<\d+>)');

class PronounInput {
  PronounInput(this.date, this.hash, this.cards, this.archive);
  final String date, hash;
  final List<PronounCard> cards;
  final PersonArchive archive;

  /// 这一天待确认的新人物的写法。
  Set<String> get fresh => {for (final c in cards) for (final MapEntry(:key, :value) in c.surfaces.entries) if (value == null) key};

  /// 要认的每一处，按编号的次序（1 号在最前）。
  late final spots = [for (final c in cards) for (final at in pronounOffsets(c.text)) (card: c, at: at)];

  /// [asWritten]：照原来写的"他""她"，不带档案里的性别——给突然换了字的那几处看第二遍用（[oddSpots]）。平时一律换成 TA。
  String userMessage({bool asWritten = false}) {
    final lines = [asWritten ? archive.text.replaceAll(RegExp('｜性别：[男女]'), '') : archive.text, '', '日期：$date', '卡片：'];
    var from = 1;
    for (final c in cards) {
      final numbered = numberPronouns(c.text, from);
      from += numbered.at.length;
      final who = [
        for (final MapEntry(:key, :value) in c.surfaces.entries)
          if (value == null) '$key（新人物）' else if (archive.byId[value] case final p?) '$key（${p.key}${p.name == key ? '' : ' ${p.name}'}）',
      ];
      // "他""她"换成 TA：语音把"她"都转成"他"，提示词说了不算也没用，模型照样往男的身上认（同一天跑 9 遍：照原文 7 遍错一整段，换成 TA 一遍没错，2026-12-29）
      lines.addAll(['[${c.key}] ${c.time}', asWritten ? numbered.text : numbered.text.replaceAll(_shown, 'TA'), '这张卡里认出的人：${who.isEmpty ? '无' : who.join('、')}']);
    }
    return [...lines, '\n一共 ${spots.length} 个编号。'].join('\n');
  }
}

/// 读这一天的快照；没有一张卡有代词或认出的人时返回 null。
Future<PronounInput?> readPronounInput(Store s, String date) async {
  final rows = [for (final r in await dayCards(s, date)) if ((r['content'] as String).trim().isNotEmpty) r];
  if (rows.isEmpty) return null;
  final canon = await canonicalPeople(s);
  final live = {for (final r in await s.q('SELECT id FROM people WHERE merged_into IS NULL AND is_self = 0 AND archived_utc_ms IS NULL')) r['id'] as String};
  final ids = [for (final r in rows) r['id'] as String];
  final surfaces = <String, Map<String, String?>>{};
  for (final m in await s.q('SELECT m.card_id, m.person_id, m.surface FROM $currentPeopleSql WHERE m.card_id IN (${List.filled(ids.length, '?').join(',')}) '
      'ORDER BY c.input_utc_ms, m.rowid', ids)) {
    final raw = m['person_id'] as String?, id = raw == null ? null : canon[raw] ?? raw;
    if (raw != null && !live.contains(id)) continue; // "我"、归档的不算
    surfaces.putIfAbsent(m['card_id'] as String, () => {})[m['surface'] as String] = id;
  }
  final cards = <PronounCard>[];
  for (final row in rows) {
    final text = row['content'] as String, who = surfaces[row['id']] ?? const <String, String?>{};
    if (who.isEmpty && pronounOffsets(text).isEmpty) continue;
    final w = utcMsToWall(row['input_tz'] as String, row['input_utc_ms'] as int);
    cards.add(PronounCard(key: 'c${cards.length + 1}', id: row['id'] as String, revision: row['revision'] as int,
        time: '${w.hour.toString().padLeft(2, '0')}:${w.minute.toString().padLeft(2, '0')}', text: text, surfaces: who));
  }
  if (cards.isEmpty) return null;
  final people = {for (final c in cards) for (final v in c.surfaces.values) ?v};
  final archive = await readArchive(s, include: people);
  final hash = contentHash(jsonEncode([
    dayPronounsPromptVersion,
    for (final c in cards) [c.id, c.revision, for (final MapEntry(:key, :value) in c.surfaces.entries) '$key=${value ?? ''}'],
    [for (final id in people.toList()..sort()) archive.byId[id]?.describe ?? id],
  ]));
  return PronounInput(date, hash, cards, archive);
}
