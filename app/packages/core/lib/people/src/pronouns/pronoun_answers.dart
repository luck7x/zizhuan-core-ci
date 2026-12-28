// "这里的'他'是谁"：AI 认不清的地方问用户一句，点一下就行（docs/understand-once-plan.md ⑤）。答过的记在 pronoun_answers，以后重新认也以它为准；
// 马上写回标注，并标记那一天要重新记账——关系、画像跟着账重写。
import '../../../infra/src/db/store.dart';
import '../domain/pronouns.dart';
import '../network/notes_jobs.dart' show markNoteDayDirty;
import '../read/current_people.dart';
import 'pronoun_check.dart' show PronounRef;
import 'pronoun_read.dart';

/// 把用户答过的换进来。
Future<List<PronounRef>> withAnswers(Store s, String cardId, String text, List<PronounRef> refs) async {
  final said = {for (final r in await s.q('SELECT quote, person_id FROM pronoun_answers WHERE card_id=?', [cardId])) r['quote'] as String: r['person_id'] as String?};
  if (said.isEmpty) return refs;
  return [
    for (final r in refs)
      if (pronounContext(text, r.at) case final q when said.containsKey(q)) (at: r.at, written: r.written, personId: said[q], name: pronounNobody, note: '你说的') else r,
  ];
}

/// 用户点了 [personId]（空 = 都不是）：[at] 这几处（一段里连着指同一个人的）一起算。
Future<void> answerPronouns(Store s, String cardId, List<int> at, String? personId) => s.tx(() async {
      final card = (await s.q('SELECT content, revision, record_date FROM cards WHERE id=? AND deleted_utc_ms IS NULL', [cardId])).firstOrNull;
      if (card == null) return;
      final text = card['content'] as String, all = pronounOffsets(text);
      for (final x in at.where(all.contains)) {
        await s.x('INSERT OR REPLACE INTO pronoun_answers (card_id, quote, person_id, created_utc_ms) VALUES (?,?,?,?)', [cardId, pronounContext(text, x), personId, s.now]);
        await s.x("UPDATE card_pronouns SET person_id=?, name='', note='你说的' WHERE card_id=? AND card_revision=? AND at=?", [personId, cardId, card['revision'], x]);
      }
      await markNoteDayDirty(s, card['record_date'] as String);
    });

/// 一段连着指同一个人的代词：[at] 是各处的位置。
typedef PronounRun = ({List<int> at, CardPronounNote first});

/// 按出现的次序，把连着指同一个人的归成一段（中间隔着"不是认识的人"的不断开）。
List<PronounRun> pronounRuns(List<CardPronounNote> notes) {
  final out = <PronounRun>[];
  for (final n in notes) {
    if (n.nobody) continue;
    if (out.isNotEmpty && out.last.first.name == n.name) {
      out.last.at.add(n.at);
    } else {
      out.add((at: [n.at], first: n));
    }
  }
  return out;
}

/// 这一天要问用户的几处：AI 认不清是谁的。[before] 是代词前面那一小段；[people] 是这张卡里认出的人（最多三个，够点了）。
typedef PronounAsk = ({String cardId, List<int> at, String before, String word, List<({String id, String name})> people});

Future<List<PronounAsk>> readPronounAsks(Store s, String date, {int max = 2}) async {
  final cards = {for (final r in await s.q('SELECT id, content FROM cards WHERE record_date=? AND deleted_utc_ms IS NULL ORDER BY input_utc_ms', [date])) r['id'] as String: r['content'] as String};
  final out = <PronounAsk>[];
  for (final MapEntry(key: id, value: notes) in (await readCardPronouns(s, cards.keys)).entries) {
    final text = cards[id]!, seen = <String, int>{}, names = <String, String>{};
    for (final n in notes) {
      if (n.personId case final p?) {
        seen[p] = (seen[p] ?? 0) + 1;
        names[p] = n.name;
      }
    }
    for (final r in await s.q('SELECT p.id, p.display_name FROM $currentPeopleSql JOIN people p ON p.id = m.person_id AND p.merged_into IS NULL AND p.is_self = 0 WHERE m.card_id=?', [id])) {
      names.putIfAbsent(r['id'] as String, () => r['display_name'] as String);
    }
    final who = names.keys.toList()..sort((a, b) => (seen[b] ?? 0) - (seen[a] ?? 0));
    for (final run in pronounRuns(notes)) {
      if (!run.first.unsure || out.length >= max || who.isEmpty) continue;
      final at = run.at.first, from = at < 26 ? 0 : at - 26;
      out.add((cardId: id, at: run.at, before: text.substring(from, at).split('\n').last, word: text.substring(at, at + (isPlural(text, at) ? 2 : 1)), people: [for (final p in who.take(3)) (id: p, name: names[p]!)]));
    }
  }
  return out;
}
