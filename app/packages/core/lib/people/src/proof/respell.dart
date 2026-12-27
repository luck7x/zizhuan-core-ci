// 把一张卡里的写法换掉，跟着正文走的都搬过去（docs/autobiography-plan.md §7.1 A3、A5）。都在调用方的事务里执行。
// 正文只能由 cards 改（CardCommands.proofText），装配时注入 [ProofText]：people 不自己造卡片命令，免得漏掉全天整理、大事、关系的协作者。
import '../../../base/src/text/text_mapping.dart';
import '../../../infra/src/db/settings_kv.dart';
import '../../../infra/src/db/store.dart';
import '../commands/person_overrides.dart';
import '../domain/day_people_check.dart';
import '../domain/identity.dart';
import '../knowledge/archive.dart';
import 'card_fixes.dart';
import 'name_fixes.dart';

/// 换一张卡的正文（新版本，不算用户编辑，不重新认人），返回新版本号。
typedef ProofText = Future<int> Function(String cardId, String text, {required int expectedRevision});

/// 换好之后的版本、正文和认人条目（写法已换；换掉的那几条说明清空：那是"为什么是听错的"，记在校对记录里）。
typedef Respelled = ({int revision, String text, List<Map> raw, TextMapping moved});

/// 0.7 上线的时刻（毫秒）：在它之前写的、之后也没编辑过的卡，校对只提议、不动正文。没有这个设置 = 没有旧卡。
const nameProofSinceSetting = 'name_proof_since';

/// 这张卡只提议、不直接改。
Future<bool> proposeOnly(Store s, String cardId) async {
  final since = int.tryParse(await readSetting(s, nameProofSinceSetting) ?? '') ?? 0;
  return (await s.q('SELECT 1 FROM cards WHERE id=? AND created_utc_ms<?2 AND updated_utc_ms<?2', [cardId, since])).isNotEmpty;
}

/// 把 [text] 里 [edits] 这几处（按位置排、不重叠，都落在 [raw] 认出的写法上）换成新的字：正文新版本 → 用户的人物纠正 → 已有的校对记录。
/// [who]（规范化的新写法 → 人物 id，空 = 不是认识的人）：换过之后是谁，不给就还是原来那个人。人物来源、新的校对记录和重建由调用方接着做。
Future<Respelled> respellCard(Store s, ProofText proofText, {required String cardId, required int revision, required String text, required List<Map> raw,
    required List<({int start, int end, String text})> edits, Map<String, String> who = const {}}) async {
  final m = TextMapping.replacing(text, edits);
  List<Map> named(List<Map> raw) => [for (final p in raw) {...p, 'hint': ?(who[normalizePersonText(p['name'] as String)] ?? p['hint'])}];
  if (m.newText == text) return (revision: revision, text: text, raw: named(raw), moved: m);
  final found = resolveDayPeople(text, raw).people, more = <Map>[], renamed = <String, String>{};
  for (final e in edits) {
    final p = found.where((p) => p.spans.contains((e.start, e.end))).firstOrNull;
    if (p == null) continue;
    more.add({'name': e.text, 'note': '', 'role': p.role == 'participant' ? 'with' : 'mentioned', 'hint': p.hint});
    renamed[normalizePersonText(p.name)] = e.text;
  }
  final now = named([...raw, ...more]); // 旧写法在新正文里找不到，求位置时自然丢掉；还有别处写着的照样留着
  final left = {for (final p in resolveDayPeople(m.newText, now).people) normalizePersonText(p.name)};
  final next = await proofText(cardId, m.newText, expectedRevision: revision);
  await movePersonOverrides(s, cardId, m, {for (final MapEntry(:key, :value) in renamed.entries) if (!left.contains(key)) key: value});
  await carryCardFixes(s, cardId, revision, next, m: m);
  return (revision: next, text: m.newText, raw: now, moved: m);
}

/// 认完一张卡：该改的名字改进正文，拿不准的、旧卡片里的只记下来等用户点。[raw] 是这次认人的条目。
Future<Respelled> proofNames(Store s, ProofText proofText, PersonArchive archive,
    {required String cardId, required int revision, required String text, required List<Map> raw}) async {
  raw = withSurnames(archive, text, raw);
  await s.x("DELETE FROM card_fixes WHERE card_id=? AND kind='name' AND state IN ('asked','proposed')", [cardId]); // 上一次认人留下、还没点的：以这次为准
  final kept = await keptNames(s, cardId), found = resolveDayPeople(text, raw).people;
  final fixes = {for (final f in planNameFixes(archive, found, kept: kept, old: await proposeOnly(s, cardId))) normalizePersonText(f.heard): f};
  final spots = [
    for (final p in found)
      if (fixes[normalizePersonText(p.name)] case final f?)
        for (final a in p.spans) (at: a, fix: f),
  ]..sort((a, b) => a.at.$1 - b.at.$1);
  final r = await respellCard(s, proofText, cardId: cardId, revision: revision, text: text, raw: raw,
      edits: [for (final x in spots) if (x.fix.state == 'applied') (start: x.at.$1, end: x.at.$2, text: x.fix.written)],
      // 用户说过不是听错的写法：AI 再说是谁听错的，也不算那个人
      who: {
        for (final p in found)
          if (kept.contains(normalizePersonText(p.name)))
            if (archive.byId[p.hint] case final who? when !isNameOf(who, normalizePersonText(p.name))) normalizePersonText(p.name): '',
      });
  for (final (:at, :fix) in spots) {
    await insertCardFix(s, cardId: cardId, revision: r.revision, at: r.moved.mapRange(at.$1, at.$2)!, heard: text.substring(at.$1, at.$2),
        written: fix.written, kind: 'name', personId: fix.personId, sure: fix.sure, reason: fix.reason, state: fix.state);
  }
  for (final f in fixes.values) {
    if (f.state == 'applied') await countHeard(s, f.personId, f.heard);
  }
  return r;
}
