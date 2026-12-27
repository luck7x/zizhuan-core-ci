// 用户对名字校对的决定（docs/autobiography-plan.md §7.1 A5）：改回去、是 TA、不是 TA、其实是别人、旧卡片一次改好。
// 都是把一张卡里的几条校对记录换成新的样子（[changeFixes]）：正文、人物来源、听错过的次数跟着变；撤销就是换回原来的样子。
import '../../../infra/src/commands/command_log.dart';
import '../../../infra/src/db/store.dart';
import '../domain/identity.dart';
import '../pipeline/person_info_runner.dart' show carryPersonInfoSeen;
import '../pipeline/person_resolver.dart' show enqueuePeopleResolutions;
import '../projection/card_people_rebuild.dart';
import '../projection/card_people_source.dart';
import '../projection/person_input.dart' show PersonRef;
import '../pronouns/pronoun_jobs.dart' show markPronounDayDirty;
import 'card_fixes.dart';
import 'respell.dart';

const proofCommandKind = 'proofNames';

/// 一条校对记录要变成的样子。
typedef FixChange = ({CardFix fix, String state, String written, String personId});

/// 正文里现在写的字。
String _shown(String state, String heard, String written) => state == 'applied' ? written : heard;

/// 把一张卡上的几条校对记录换成新的样子。[changes] 都是这张卡当前版本上的。[was]（规范化的写法 → 人物 id）：换回听成的写法时，它原来对到的人；
/// 不给就是不算认识的人。在调用方的事务里。
Future<void> changeFixes(Store s, ProofText proofText, String cardId, List<FixChange> changes, {Map<String, String> was = const {}}) async {
  final card = (await s.q('SELECT * FROM cards WHERE id=?', [cardId])).single;
  final text = card['content'] as String, source = await currentCardPeople(s, card);
  final edits = [
    for (final c in changes)
      if (_shown(c.fix.state, c.fix.heard, c.fix.written) != _shown(c.state, c.fix.heard, c.written))
        (start: c.fix.start, end: c.fix.end, text: _shown(c.state, c.fix.heard, c.written)),
  ]..sort((a, b) => a.start - b.start);
  final names = [for (final c in changes) if (c.fix.kind == 'name') c];
  final r = await respellCard(s, proofText, cardId: cardId, revision: card['revision'] as int, text: text,
      raw: source == null ? const [] : rawOfContent(source.content), edits: edits,
      who: {for (final c in names) normalizePersonText(_shown(c.state, c.fix.heard, c.written)): c.state == 'applied' ? c.personId : was[normalizePersonText(c.fix.heard)] ?? ''});
  for (final c in changes) {
    await s.x('UPDATE card_fixes SET state=?, written=?, person_id=? WHERE id=?', [c.state, c.written, c.personId, c.fix.id]);
  }
  for (final (person, heard) in {for (final c in names) if (c.fix.state == 'applied') (c.fix.personId, c.fix.heard)}) {
    await countHeard(s, person, heard, by: -1);
  }
  for (final (person, heard) in {for (final c in names) if (c.state == 'applied') (c.personId, c.fix.heard)}) {
    await countHeard(s, person, heard);
  }
  // 还没认过这一版（刚改过记录时间）的：正文先改，人物等重新认人
  if (source != null) {
    await replaceCardPeople(s, cardId, revision: r.revision, source: dayPeopleContent(cardId, r.text, r.raw));
    await carryPersonInfoSeen(s, source.content.evidenceKeys.toSet(), 'card:$cardId');
    await rebuildCardPeople(s, cardId);
    await enqueuePeopleResolutions(s, cardId: cardId);
  }
  if (edits.isNotEmpty) await markPronounDayDirty(s, card['record_date'] as String);
}

/// 改动之前，这张卡里各写法（规范化）对到的人：撤销时照原样对回去。
Map<String, String> _hints(CardPeopleSource? source) => {for (final p in source?.content.input.refs ?? const <PersonRef>[]) normalizePersonText(p.surface): p.hint};

Map<String, Object?> _json(CardFix f, {String? state, String? written, String? personId}) =>
    {'id': f.id, 'card': f.cardId, 'state': state ?? f.state, 'written': written ?? f.written, 'person': personId ?? f.personId};

/// 确认人物时把 [heardNorm] 这个写法改成 [written]（没有校对记录的先补上）。返回记进命令的改动。在调用方的事务里。
Future<List<Map<String, Object?>>> fixWritten(Store s, ProofText proofText, String cardId,
    {required String heardNorm, required String written, required String personId}) async {
  final card = (await s.q('SELECT * FROM cards WHERE id=?', [cardId])).single, source = await currentCardPeople(s, card);
  if (source == null) return const [];
  final text = card['content'] as String;
  final before = {for (final f in (await readCardFixes(s, [cardId]))[cardId] ?? const <CardFix>[]) (f.start, f.end): f};
  final hint = _hints(source)[heardNorm] ?? '';
  final spans = [
    for (final p in source.content.input.refs)
      if (normalizePersonText(p.surface) == heardNorm)
        for (final o in source.content.input.occurrences)
          if (o.ref == p.ref && o.origin == 'mention')
            for (final a in o.spans) (source.content.segments[o.segment].$1 + a.$1, source.content.segments[o.segment].$1 + a.$2),
  ];
  for (final at in spans) {
    if (before.containsKey(at)) continue;
    await insertCardFix(s, cardId: cardId, revision: card['revision'] as int, at: at, heard: text.substring(at.$1, at.$2), written: written,
        kind: 'name', personId: personId, sure: 'certain', reason: '你说这里写错了', state: 'asked');
  }
  final rows = [for (final f in (await readCardFixes(s, [cardId]))[cardId] ?? const <CardFix>[]) if (spans.contains((f.start, f.end))) f];
  await changeFixes(s, proofText, cardId, [for (final f in rows) (fix: f, state: 'applied', written: written, personId: personId)]);
  return [
    for (final f in rows)
      {'from': before.containsKey((f.start, f.end)) ? _json(f) : null, 'was': hint, 'to': _json(f, state: 'applied', written: written, personId: personId)},
  ];
}

/// 撤销：把命令记下的改动（[fixes]：每条 from → to）换回来。之后又改过、卡片删了的跳过；一条都没换回来返回 false。在撤销的事务里。
Future<bool> undoFixes(Store s, ProofText proofText, List<Map> fixes) async {
  final byCard = <String, List<Map>>{};
  for (final f in fixes) {
    (byCard[(f['to'] as Map)['card'] as String] ??= []).add(f);
  }
  final now = await readCardFixes(s, byCard.keys);
  var any = false;
  for (final MapEntry(key: card, value: list) in byCard.entries) {
    if ((await s.q('SELECT 1 FROM cards WHERE id=? AND deleted_utc_ms IS NULL', [card])).isEmpty) continue;
    final rows = {for (final f in now[card] ?? const <CardFix>[]) f.id: f}, back = <FixChange>[], made = <String>[], was = <String, String>{};
    for (final f in list) {
      final to = f['to'] as Map, from = f['from'] as Map?, row = rows[to['id']];
      if (row == null || row.state != to['state'] || row.written != to['written'] || row.personId != to['person']) continue;
      back.add((fix: row, state: from?['state'] as String? ?? 'asked', written: from?['written'] as String? ?? row.written, personId: from?['person'] as String? ?? row.personId));
      if (from == null) made.add(row.id);
      if (f['was'] case final String id when id.isNotEmpty) was[normalizePersonText(row.heard)] = id;
    }
    if (back.isEmpty) continue;
    any = true;
    await changeFixes(s, proofText, card, back, was: was);
    for (final id in made) {
      await s.x('DELETE FROM card_fixes WHERE id=?', [id]);
    }
  }
  return any;
}

class ProofCommands {
  ProofCommands(this.s, this.proofText);
  final Store s;
  final ProofText proofText;

  /// 改回去（已改的），或"不是 TA"（问你的、旧卡片里找到的）：这张卡里同一个写法一起，以后不再改也不再问。返回命令 ID。
  Future<String> revert(List<String> fixIds) => _run(fixIds, (f) => (fix: f, state: 'reverted', written: f.written, personId: f.personId));

  /// 是 TA：正文改过来。[fixIds] 可以是很多张卡的（旧卡片一次改好）；已经变了的跳过，一条都不剩才算过期。
  Future<String> accept(List<String> fixIds) => _run(fixIds, (f) => (fix: f, state: 'applied', written: f.written, personId: f.personId));

  /// 其实是别人：正文写成 [personId] 的名字。
  Future<String> reassign(String fixId, String personId) => s.tx(() async {
        final person = (await s.q('SELECT display_name FROM people WHERE id=? AND merged_into IS NULL AND archived_utc_ms IS NULL AND is_self=0', [personId])).firstOrNull;
        if (person == null) throw CommandRejected('no_person');
        return _run([fixId], (f) => (fix: f, state: 'applied', written: person['display_name'] as String, personId: personId));
      });

  Future<String> _run(List<String> ids, FixChange Function(CardFix f) change) => s.tx(() async {
        final want = ids.toSet(), cards = <String>{};
        for (final id in want) {
          final r = await s.q('SELECT card_id FROM card_fixes WHERE id=?', [id]);
          if (r.isNotEmpty) cards.add(r.single['card_id'] as String);
        }
        final fixes = await readCardFixes(s, cards), done = <Map<String, Object?>>[];
        int? revision;
        for (final MapEntry(key: card, value: rows) in fixes.entries) {
          final live = await s.q('SELECT * FROM cards WHERE id=? AND deleted_utc_ms IS NULL', [card]);
          if (live.isEmpty) continue;
          final picked = [for (final f in rows) if (want.contains(f.id)) f];
          // 同一张卡里同一个写法、同一个人的一起变（代码分不清哪一处例外）
          final same = [for (final f in rows) if (picked.any((p) => p.kind == 'name' && f.kind == 'name' && p.heard == f.heard && p.personId == f.personId && p.state == f.state || p.id == f.id)) f];
          final changes = [for (final f in same) change(f)];
          if (changes.isEmpty) continue;
          revision = live.single['revision'] as int;
          final was = _hints(await currentCardPeople(s, live.single));
          await changeFixes(s, proofText, card, changes);
          done.addAll([for (final c in changes) {'from': _json(c.fix), 'was': was[normalizePersonText(c.fix.heard)] ?? '', 'to': _json(c.fix, state: c.state, written: c.written, personId: c.personId)}]);
        }
        if (done.isEmpty) throw CommandRejected('stale');
        final one = fixes.length == 1;
        return CommandJournal(s).record(proofCommandKind, cardId: one ? fixes.keys.single : null, expectedRevision: one ? revision : null, args: {'fixes': done});
      });
}
