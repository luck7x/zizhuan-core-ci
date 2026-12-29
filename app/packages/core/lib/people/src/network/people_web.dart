// 主动把人和人连起来（2026-12-29，docs/understand-once-plan.md §10；用户："希望 AI 能主动构建人物与人物之间的关系"）。
// 来龙去脉（story_*）只写日记里两人一起出现过的；这一步一次看全部人的资料和账，把资料里写明的（"对象（苏雨）的导师"）、推得出来的也连上。
// 结果就放在 pair_stories 里（prompt_version = [peopleWebPromptVersion]），关系网、画像、面板照常读：日记里写出说法的以日记的为准，你标的最优先。
// 什么时候做：人物资料一变就做；只是日记多了，隔 [webEvery] 做一次。划掉的（[peopleWebNoSetting]）以后不再连。
import 'dart:convert';

import '../../../base/src/content_hash.dart';
import '../../../infra/src/db/settings_kv.dart';
import '../../../infra/src/db/store.dart';
import '../ai/person_network_assets.dart' show pairStoryPromptVersion, peopleWebPromptVersion;
import '../domain/model_refs.dart' show refOf;
import '../knowledge/archive.dart';
import 'circles.dart';
import 'ledger.dart';
import 'person_network.dart' show canonicalPeople;
import 'story_input.dart' show maxPairLabel, nothingBetween;

/// 和来龙去脉同一种任务，用这个代替"谁|谁"。
const webSubject = 'web';
const peopleWebSetting = 'people_web', peopleWebNoSetting = 'people_web_no'; // 上次做的时候的指纹和时间；用户划掉的那些对
const webEvery = Duration(hours: 20);
const _maxEvents = 160;

class WebInput {
  WebInput(this.archive, this.known, this.no, this.events, this.message, this.who, this.told);
  final PersonArchive archive;
  final Set<String> known, no; // 已经有说法的对；用户划掉的对
  final Map<String, LedgerEntry> events;
  final String message, who, told; // 两个指纹：人物资料这边、账这边
  String get hash => contentHash('$who|$told');
}

Future<Set<String>> _rejected(Store s, Map<String, String> canon) async => {
      for (final k in jsonDecode(await readSetting(s, peopleWebNoSetting) ?? '[]') as List)
        if ('$k'.split('|') case [final a, final b]) pairKeyOf(canon[a] ?? a, canon[b] ?? b),
    };

/// 不到两个人时返回 null。
Future<WebInput?> readWebInput(Store s) async {
  final archive = await readArchive(s);
  if (archive.people.length < 2) return null;
  await addCircles(s, archive);
  final canon = await canonicalPeople(s), known = <String, String>{}, stories = <String, String>{};
  for (final MapEntry(:key, :value) in archive.userPairs.entries) {
    known[key] = value.map((u) => u.text((id) => archive.byId[id]!.key)).join('；');
  }
  for (final c in await readCircles(s)) {
    if (c.bond.isEmpty) continue;
    final ids = [for (final id in c.members) if (archive.byId.containsKey(id)) id];
    for (var i = 0; i < ids.length; i++) {
      for (var j = i + 1; j < ids.length; j++) {
        known.putIfAbsent(pairKeyOf(ids[i], ids[j]), () => '${archive.byId[ids[i]]!.key} 与 ${archive.byId[ids[j]]!.key}：${c.bond}');
      }
    }
  }
  for (final r in await s.q("SELECT a_person_id, b_person_id, label FROM pair_stories WHERE label <> '' AND prompt_version <> '$peopleWebPromptVersion' ORDER BY pair_key")) {
    final a = canon[r['a_person_id']], b = canon[r['b_person_id']];
    if (a != b && archive.byId.containsKey(a) && archive.byId.containsKey(b) && !known.containsKey(pairKeyOf(a!, b!))) {
      stories[pairKeyOf(a, b)] = '${archive.byId[a]!.key} 与 ${archive.byId[b]!.key}：${r['label']}';
    }
  }
  final no = await _rejected(s, canon);
  int people(LedgerEntry e) => archive.people.where((p) => e.acts(p.id, [p.name, ...p.aliases]) || [p.name, ...p.aliases].any((n) => n.length >= 2 && e.text.contains(n))).length;
  final counted = [for (final e in await readLedger(s)) if (people(e) case final n when n > 0) (e: e, n: n > 1 ? 2 : 1)];
  final kept = counted.length <= _maxEvents
      ? {for (final x in counted) x.e}
      : {for (final x in ([...counted]..sort((x, y) => x.n != y.n ? y.n - x.n : y.e.date.compareTo(x.e.date))).take(_maxEvents)) x.e};
  final events = {for (final (i, x) in [for (final x in counted) if (kept.contains(x.e)) x].indexed) 'e${i + 1}': x.e};
  final folk = [for (final p in archive.people) [p.line, if (p.circles.isNotEmpty) '圈子：${p.circles.join('、')}'].join('｜')];
  final lines = [for (final MapEntry(:key, :value) in events.entries) '[$key] ${value.date} ${value.text}'];
  return WebInput(archive, {...known.keys, ...stories.keys}, no, events, [
    '人物：', ...folk,
    '\n已经知道的（不用再写）：${known.isEmpty && stories.isEmpty ? '无' : ''}', for (final k in [...known.values, ...stories.values]) '- $k',
    if (no.isNotEmpty) ...['\n用户说不对的（不要再写）：', for (final k in no) if (k.split('|').every(archive.byId.containsKey)) '- ${k.split('|').map((id) => archive.byId[id]!.key).join(' 与 ')}'],
    '\n账：${lines.isEmpty ? '还没有' : ''}', ...lines,
  ].join('\n'), contentHash(jsonEncode([peopleWebPromptVersion, folk, [...known.keys]..sort(), [...no]..sort()])), contentHash(jsonEncode([[for (final e in events.values) e.text], [...stories.keys]..sort()])));
}

/// 该不该做：没做过、人物资料变了；或者日记变了、离上次够久了。
Future<bool> webDue(Store s, WebInput input) async {
  final last = switch (await readSetting(s, peopleWebSetting)) { final String t => jsonDecode(t) as Map, _ => null };
  if (last == null || last['who'] != input.who) return true;
  return last['told'] != input.told && s.now - (last['at'] as int) >= webEvery.inMilliseconds;
}

/// 没人明说的"同实验室""同群群友""同门师兄弟"：只是同在一处，归圈子，不一对一对连（真实数据里一次连出六条，图就乱了）。
final _circleOnly = RegExp('^(?:同|共同|都)|群友|认识');

/// 连好的一对。[from]：依据的账（notes.id）。
typedef WebLink = ({String a, String b, String label, String how, String why, List<String> from});

/// [wants]：资料里明明写到了另一个人、却没连上的（返修一次）。单条不对就丢掉。
({List<WebLink>? links, List<String> structural, List<String> wants}) checkWeb(Object? raw, WebInput input) {
  if (raw is! Map || raw['links'] is! List) return (links: null, structural: const ['顶层应是 {"links": [...]}'], wants: const []);
  final archive = input.archive, out = <String, WebLink>{};
  bool names(ArchivePerson p, String t) => [p.name, ...p.aliases].any((n) => n.length >= 2 && t.contains(n));
  // 资料里谁写到了谁
  final written = {
    for (final p in archive.people)
      for (final q in archive.people)
        if (p != q && names(q, [...p.toMe, ...p.fields, p.note].join('\n'))) pairKeyOf(p.id, q.id),
  };
  // 编号去掉："王宁（P2）""P2 王宁"留名字，单独一个 P2 换成名字
  String plain(Object? x) {
    if (x is! String) return '';
    var t = x.replaceAll(RegExp(r'\s*[（(\[【]\s*[Pe]\d{1,3}(?:\s*[、,，]\s*[Pe]\d{1,3})*\s*[）)\]】]'), '').replaceAll(RegExp(r'\s*(?<![A-Za-z0-9])e\d{1,3}(?![A-Za-z0-9])\s*'), '');
    for (final p in archive.people) {
      t = t.replaceAll(RegExp('(?<![A-Za-z0-9])${p.key}(?![0-9])\\s*(?:${RegExp.escape(p.name)})?'), p.name);
    }
    return t.trim();
  }
  for (final e in raw['links'] as List) {
    if (e is! Map) continue;
    final a = archive.byKey[refOf(e['a'])], b = archive.byKey[refOf(e['b'])], label = plain(e['label']), why = plain(e['why']);
    if (a == null || b == null || a == b || label.length < 2 || label.length > maxPairLabel || why.isEmpty || names(a, label) || names(b, label)) continue;
    final pair = pairKeyOf(a.id, b.id), refs = [for (final k in e['from'] is List ? e['from'] as List : const []) '$k'.trim()];
    if (input.known.contains(pair) || input.no.contains(pair) || out.containsKey(pair)) continue;
    // 依据的那件事得真是他们俩之间的：同一小句里写着两个人，或者就是他们俩的事；没有的，就得是资料里看出来的
    final both = [
      for (final k in refs)
        if (input.events[refOf(k, prefix: 'e')] case final x?)
          if (x.text.split(RegExp('[，。！？；：]')).any((c) => names(a, c) && names(b, c)) || [a, b].every((p) => x.involves(p.id)) && {...x.who, ...x.to}.where((w) => w != ledgerMe).length <= 2) x.id,
    ];
    if (both.isEmpty && !refs.any((k) => k.contains('资料'))) continue;
    final how = written.contains(pair) ? 'said' : both.isEmpty ? 'sense' : const {'said', 'event', 'sense'}.contains(e['how']) ? e['how'] as String : 'sense';
    if (how != 'said' && _circleOnly.hasMatch(label) || nothingBetween(why)) continue;
    out[pair] = (a: pair.split('|').first, b: pair.split('|').last, label: label, how: how, why: why, from: both);
  }
  return (links: out.values.toList(), structural: const [], wants: [
    for (final k in written)
      if (!out.containsKey(k) && !input.known.contains(k) && !input.no.contains(k)) '资料里写到了，却没有连上：${k.split('|').map((id) => '${archive.byId[id]!.key} ${archive.byId[id]!.name}').join(' 和 ')}',
  ]);
}

/// 换上新的一批（在发布的事务里）。日记里一起出现过、但看不出说法的那些对，只补上说法，它自己的指纹不动。
Future<void> writeWeb(Store s, WebInput input, List<WebLink> links, String model) async {
  await s.x("UPDATE pair_stories SET label='', story='', how='sense', prompt_version=? WHERE prompt_version=? AND source_hash<>''", [pairStoryPromptVersion, peopleWebPromptVersion]);
  await s.x('DELETE FROM pair_stories WHERE prompt_version=?', [peopleWebPromptVersion]);
  for (final l in links) {
    await s.x(
      'INSERT INTO pair_stories (pair_key, a_person_id, b_person_id, label, how, now, tone, story, note_ids_json, source_hash, generated_utc_ms, model, prompt_version) '
      "VALUES (?,?,?,?,?,'','plain',?,?,'',?,?,?) ON CONFLICT(pair_key) DO UPDATE SET label=excluded.label, how=excluded.how, story=excluded.story, "
      "note_ids_json=excluded.note_ids_json, prompt_version=excluded.prompt_version WHERE pair_stories.label=''",
      [pairKeyOf(l.a, l.b), l.a, l.b, l.label, l.how, l.why, jsonEncode(l.from), s.now, model, peopleWebPromptVersion],
    );
  }
  await writeSetting(s, peopleWebSetting, jsonEncode({'who': input.who, 'told': input.told, 'at': s.now}));
}

/// 用户划掉 / 撤回划掉 AI 连的这一对。
Future<void> rejectWeb(Store s, String pair, {required bool no}) async {
  final keys = {for (final k in jsonDecode(await readSetting(s, peopleWebNoSetting) ?? '[]') as List) '$k'};
  no ? keys.add(pair) : keys.remove(pair);
  await writeSetting(s, peopleWebNoSetting, jsonEncode([...keys]));
}
