// 写错的"他 / 她"（docs/autobiography-plan.md §7.1 A6）：指的人填了性别、和写的字对不上，就改这个字。长度不变，人物和位置都不受影响，
// 只是一起跟到新版本。旧卡片只提议；用户改回去过的那一处不再改。在"他 / 她"的发布事务里执行。
import '../../../infra/src/db/store.dart';
import '../domain/model_refs.dart' show withoutRefs;
import '../domain/pronouns.dart';
import '../knowledge/archive.dart';
import '../projection/card_people_rebuild.dart';
import '../projection/card_people_source.dart';
import '../pronouns/pronoun_check.dart' show PronounRef;
import 'card_fixes.dart';
import 'respell.dart';

/// 返回卡片现在的版本，和写的字已经改对的代词。
Future<(int, List<PronounRef>)> proofPronouns(Store s, ProofText proofText, PersonArchive archive,
    {required String cardId, required int revision, required String text, required List<PronounRef> refs}) async {
  final before = (await readCardFixes(s, [cardId]))[cardId] ?? const <CardFix>[];
  final kept = {for (final f in before) if (f.kind == 'pronoun' && f.state == 'reverted') f.start};
  await s.x("DELETE FROM card_fixes WHERE card_id=? AND kind='pronoun' AND state='proposed'", [cardId]); // 还没过目的：以这次为准
  final wrong = [
    for (final r in refs)
      if (r.personId != null && !kept.contains(r.at) && pronounMismatch(r.written, archive.byId[r.personId]?.gender ?? '')) r,
  ];
  if (wrong.isEmpty) return (revision, refs);
  final old = await proposeOnly(s, cardId);
  var now = revision;
  if (!old) {
    final card = (await s.q('SELECT * FROM cards WHERE id=?', [cardId])).single, source = await currentCardPeople(s, card);
    final r = await respellCard(s, proofText, cardId: cardId, revision: revision, text: text, raw: source == null ? const [] : rawOfContent(source.content),
        edits: [for (final r in wrong) (start: r.at, end: r.at + 1, text: _other(r.written))]);
    now = r.revision;
    if (source != null) {
      await replaceCardPeople(s, cardId, revision: now, source: dayPeopleContent(cardId, r.text, r.raw));
      await rebuildCardPeople(s, cardId);
    }
  }
  for (final r in wrong) {
    await insertCardFix(s, cardId: cardId, revision: now, at: (r.at, r.at + 1), heard: r.written, written: _other(r.written), kind: 'pronoun',
        personId: r.personId!, sure: 'certain', reason: withoutRefs(r.note), state: old ? 'proposed' : 'applied');
  }
  return (now, old ? refs : [for (final r in refs) wrong.contains(r) ? (at: r.at, written: _other(r.written), personId: r.personId, name: r.name, note: r.note) : r]);
}

String _other(String written) => written == '他' ? '她' : '他';
