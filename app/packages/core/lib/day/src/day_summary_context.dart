// 全天整理的输入快照（docs/m3-day-summary-plan §3）：这一天的卡片原文、小句、人物名单。每次尝试固定一份，之后只用它。
import 'dart:convert';

import '../../base/src/clauses.dart';
import '../../base/src/logical_day.dart';
import '../../cards/src/day_cards.dart';
import '../../cards/src/images.dart' show imageNoteLine;
import '../../infra/src/db/store.dart';
import '../../people/src/pipeline/day_people_jobs.dart' show dayPeopleCards;
import '../../people/src/domain/pronouns.dart' show annotatePronouns;
import '../../people/src/pronouns/pronoun_read.dart' show CardPronounNote, readCardPronouns;
import '../../people/src/read/current_people.dart';

class DayCard {
  const DayCard({required this.key, required this.id, required this.revision, required this.text, required this.tz,
      required this.boundaryMin, required this.inputUtcMs, this.notes = const []});
  final String key, id, text, tz; // key = c1、c2…（按记录时间）
  final int revision, boundaryMin, inputUtcMs;
  final List<String> notes; // 图片说明行（card-images-plan §4），跟在原文小句后面
}

class DayClause {
  const DayClause(this.id, this.card, this.start, this.end, this.text, {String? shown}) : shown = shown ?? text;
  final String id, card, text; // id = c1.3；card = c1
  final int start, end;

  /// 给模型看的这一句：原文里的"他 / 她"带上指代标注（docs/person-views-plan.md §3）；核对仍用 [text]。
  final String shown;
}

/// 名单里的一个人。已确认的人按 person_id 去重；待确认的称呼按"卡片 + pending key"各算一个（不按称呼跨卡合并）。
class DayPerson {
  const DayPerson(this.id, this.name, this.descriptor, this.refs, {this.pendingIn});
  final String id, name; // id = P1…
  final String? descriptor, pendingIn; // pendingIn：待确认时出自哪张卡（c2）
  final List<Map<String, Object?>> refs; // {card, person_id | pending, surface}
}

class DayInput {
  const DayInput(this.date, this.hash, this.cards, this.clauses, this.people, {this.recognizing = 0});
  final String date, hash;
  final List<DayCard> cards;
  final List<DayClause> clauses;
  final List<DayPerson> people;
  final int recognizing; // 快照时还没认人的卡片数（人物名单可能不全）

  /// 某个时刻（utc ms，按 [tz] 的墙上时间）从这一天 0 点起的分钟数。
  int minutesOf(int utcMs, String tz) => dayMinutesOf(date, utcMs, tz);

  /// 发给模型的 user 消息（§3.3，与实验的 user_message 同格式）。
  String userMessage() {
    final d = DateTime.parse('${date}T00:00:00Z'), b = cards.isEmpty ? 240 : cards.last.boundaryMin;
    String clock(int m) => '${(m ~/ 60).toString().padLeft(2, '0')}:${(m % 60).toString().padLeft(2, '0')}';
    final out = ['日期：$date（这一天从 ${clock(b)} 到次日 ${clock(b)}）', '人物名单：'];
    out.addAll(people.isEmpty
        ? ['（无）']
        : [for (final p in people) '${p.id} ${p.name}${p.pendingIn == null ? '' : '（${p.pendingIn} 待确认）'}${p.descriptor == null ? '' : '（${p.descriptor}）'}']);
    out.add('卡片（按记录时间）：');
    for (final c in cards) {
      final w = utcMsToWall(c.tz, c.inputUtcMs);
      out.add('[${c.key}] 记录于 ${dayOf(w).isAfter(d) ? '次日 ' : ''}${clock(w.hour * 60 + w.minute)}');
      out.addAll([for (final x in clauses.where((x) => x.card == c.key)) '${x.id} ${x.shown.trim()}']);
      out.addAll(c.notes);
    }
    return out.join('\n');
  }
}

int dayMinutesOf(String date, int utcMs, String tz) {
  final w = utcMsToWall(tz, utcMs);
  return dayOf(w).difference(DateTime.parse('${date}T00:00:00Z')).inDays * 1440 + w.hour * 60 + w.minute;
}

/// 读这一天的快照；没有卡片返回 null。
Future<DayInput?> readDayInput(Store s, String date) async {
  final rows = await dayCards(s, date);
  if (rows.isEmpty) return null;
  final cards = [
    for (final (i, r) in rows.indexed)
      DayCard(key: 'c${i + 1}', id: r['id'] as String, revision: r['revision'] as int, text: r['content'] as String,
          tz: r['input_tz'] as String, boundaryMin: r['day_boundary_min'] as int, inputUtcMs: r['input_utc_ms'] as int,
          notes: [for (final n in imageNotesOfRow(r)) imageNoteLine(n, r['input_tz'] as String, date)]),
  ];
  final pronouns = await readCardPronouns(s, [for (final c in cards) c.id]);
  final clauses = [
    for (final c in cards)
      for (final (i, (a, b)) in splitClauses(c.text).indexed)
        DayClause('${c.key}.${i + 1}', c.key, a, b, c.text.substring(a, b), shown: annotatePronouns(c.text.substring(a, b), {
          for (final p in pronouns[c.id] ?? const <CardPronounNote>[]) if (p.at >= a && p.at < b) p.at - a: p.name,
        })),
  ];
  final key = {for (final c in cards) c.id: c.key};
  final ms = await s.q(
    'SELECT m.card_id, m.card_revision, m.selectors, m.person_id, m.pending_key AS pending_person_key, m.surface, m.descriptor, p.display_name '
    'FROM $currentPeopleSql LEFT JOIN people p ON p.id = m.person_id '
    'WHERE c.id IN (${List.filled(cards.length, '?').join(',')}) AND COALESCE(p.is_self, 0) = 0 '
    'ORDER BY c.input_utc_ms, c.id, m.segment, m.rowid',
    [for (final c in cards) c.id],
  );
  final groups = <String, List<Row>>{};
  for (final m in ms) {
    final g = m['person_id'] != null ? 'p:${m['person_id']}' : 'q:${m['card_id']}:${m['pending_person_key']}';
    groups.putIfAbsent(g, () => []).add(m);
  }
  final people = [
    for (final (i, g) in groups.values.indexed)
      DayPerson(
        'P${i + 1}',
        (g.first['display_name'] ?? g.first['surface']) as String,
        g.map((m) => m['descriptor'] as String?).firstWhere((x) => x != null && x.isNotEmpty, orElse: () => null),
        [
          for (final m in {for (final m in g) '${m['card_id']}|${m['person_id'] ?? m['pending_person_key']}|${m['surface']}': m}.values)
            // 人物引用（docs/day-layer-plan.md §4.8）：带出处版本与定位签名，v2 发布的条目人物关联直接用它
            {'card': m['card_id'], 'card_revision': m['card_revision'], 'selectors': jsonDecode(m['selectors'] as String),
              if (m['person_id'] != null) 'person_id': m['person_id'] else 'pending': m['pending_person_key'], 'surface': m['surface']},
        ],
        pendingIn: g.first['person_id'] == null ? key[g.first['card_id']] : null,
      ),
  ];
  return DayInput(date, dayHashOf(rows), cards, clauses, people, recognizing: (await dayPeopleCards(s, date)).length);
}
