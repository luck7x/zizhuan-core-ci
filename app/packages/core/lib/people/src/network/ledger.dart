// 账本（docs/understand-once-plan.md ②③）：每天读一遍日记记下的一件件事（notes，about = event）。这里是读它的地方——画像、自画像、当天页都从这里取，
// 不再各自重读原文、各猜各的"他是谁"。人都沿合并归到现在的人。
import 'dart:convert';

import '../../../infra/src/db/store.dart';
import 'person_network.dart' show canonicalPeople;

/// 分量到这么多的事：当天页放最前面，画像和自画像必须写到。
const heavyWeight = 4;

/// 参与的人写成：[ledgerMe]（用户自己）、人物 id，或称呼（店员、我爸）。
const ledgerMe = 'me';

/// 怎么知道的。
const knownKinds = {'亲历', '听说', '我猜', '做梦', '刷到'};

typedef Feeling = ({String word, bool said, String quote});

class LedgerEntry {
  const LedgerEntry({required this.id, required this.cardId, required this.date, required this.kind, required this.text, required this.quote, required this.weight,
      required this.who, required this.to, required this.known, required this.teller, required this.think, required this.did, required this.now, required this.guess, required this.feel});
  final String id, cardId, date, kind, text, quote, known, teller, think, did, now, guess;
  final int weight;
  final List<String> who, to;
  final List<Feeling> feel;

  bool get heavy => weight >= heavyWeight;

  /// 有用户猜的成分。
  bool get guessed => known == '我猜' || guess.isNotEmpty;

  /// 和用户自己有关：自己做的、对着自己的，或者写了自己怎么想、什么感受。只是别人之间的不算。
  bool get mine => who.contains(ledgerMe) || to.contains(ledgerMe) || feel.isNotEmpty || think.isNotEmpty;

  /// [person] 是这件事里的人（记账时写在"谁 → 谁"里的）；只在正文里被提到的不算。
  bool involves(String person) => who.contains(person) || to.contains(person);

  /// 同上，再加上正文里有一小句是从 TA 开头的（"周默说……"）：模型常漏写参与的人。[names]：TA 的名字和别名。
  bool acts(String person, Iterable<String> names) =>
      involves(person) || text.split(RegExp('[，。！？；：、“”]')).any((c) => names.any((n) => n.length >= 2 && c.startsWith(n) && c.length > n.length && !c.startsWith('$n的')));

  /// 全部文字（核对画像里写到的名字用）。
  String get all => [text, think, did, now, guess, teller, quote].join('\n');
}

/// 全部的事（按日期、卡片、记下的次序）。[person]：只要涉及 TA 的（合并后的 id）；[date]：只要这一天的。
Future<List<LedgerEntry>> readLedger(Store s, {String? person, String? date}) async {
  final canon = await canonicalPeople(s);
  final ids = person == null ? const <String>[] : [person, for (final MapEntry(:key, :value) in canon.entries) if (value == person && key != person) key];
  String ref(Object? x) => canon[x] ?? '$x';
  List<String> refs(Object? l) => {for (final x in l as List? ?? const []) ref(x)}.toList();
  return [
    for (final r in await s.q(
        "SELECT n.*, c.record_date FROM notes n JOIN cards c ON c.id = n.card_id AND c.deleted_utc_ms IS NULL WHERE n.about = 'event' AND n.revoked_utc_ms IS NULL "
        "${date == null ? '' : 'AND c.record_date = ? '}${ids.isEmpty ? '' : 'AND (${List.filled(ids.length, 'instr(n.with_json, ?) > 0').join(' OR ')}) '}"
        'ORDER BY c.record_date, c.input_utc_ms, n.rowid',
        [?date, ...ids]))
      () {
        final d = jsonDecode(r['detail_json'] as String) as Map;
        String text(String k) => d[k] as String? ?? '';
        return LedgerEntry(
          id: r['id'] as String, cardId: r['card_id'] as String, date: r['record_date'] as String, kind: r['kind'] as String, text: r['text'] as String,
          quote: r['quote'] as String, weight: r['weight'] as int, who: d['who'] == null ? const [ledgerMe] : refs(d['who']), to: refs(d['to']),
          known: d['known'] as String? ?? '亲历', teller: text('teller'), think: text('think'), did: text('did'), now: text('now'), guess: text('guess'),
          feel: [for (final f in d['feel'] as List? ?? const []) (word: (f as Map)['word'] as String, said: f['said'] == true, quote: f['quote'] as String? ?? '')],
        );
      }(),
  ];
}

/// 参与的人 → 名字："你"、现在的名字、或称呼。
Future<String Function(String ref)> ledgerNames(Store s) async {
  final names = {for (final r in await s.q('SELECT id, display_name FROM people')) r['id'] as String: r['display_name'] as String};
  return (String ref) => ref == ledgerMe ? '你' : names[ref] ?? ref;
}

/// 给模型看的一条：[key] 是它写依据用的编号。[about]：在写谁的画像——只是提到 TA 的事不标 ★，写明"只提到"。
String ledgerLine(String key, LedgerEntry e, String Function(String ref) name, {String? about}) {
  final aside = about != null && !e.involves(about);
  final feel = [for (final f in e.feel) '${f.word}${f.said ? '' : '（看出来的）'}'].join('、');
  return [
    '[$key] ${e.date} ${aside ? '只提到${name(about)}' : '分量${e.weight}${e.heavy ? '★' : ''}'} ${e.known}${e.teller.isEmpty ? '' : '（${e.teller}说的）'}',
    '${e.who.map(name).join('、')} → ${e.to.isEmpty ? '—' : e.to.map(name).join('、')}',
    e.text,
    if (e.think.isNotEmpty) '你怎么想：${e.think}',
    if (feel.isNotEmpty) '你的感受：$feel',
    if (e.did.isNotEmpty) '你当时：${e.did}',
    if (e.now.isNotEmpty) '现在：${e.now}',
    if (e.guess.isNotEmpty) '只是你猜的：${e.guess}',
    '原话：「${e.quote}」',
  ].join('｜');
}

/// 这一天心里最重的事（当天页最上面）：最重的在前。
Future<List<LedgerEntry>> readHeavy(Store s, String date) async =>
    [for (final e in await readLedger(s, date: date)) if (e.heavy) e]..sort((a, b) => b.weight - a.weight);
