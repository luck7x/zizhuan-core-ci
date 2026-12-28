// 自画像的读取（docs/autobiography-plan.md §7.3 B）：最近一个月的那版就是现在的；过去的月份留着。划掉过的话不给（页面、别人的画像、聊天都读这里）。
import 'dart:convert';

import '../../../infra/src/db/store.dart';

/// 依据：[card] 是哪张卡片（你亲口说的为空），[quote] 是原话。
typedef SelfBasis = ({String? card, String date, String quote});

/// 自画像里的一条。[kind]：look / want / dodge / trigger / loop / guess / relief（你的样子、在意的、躲着的、碰到什么会起反应、说的和做的、怎么猜别人、
/// 怎么缓过来），别的栏为空；[title]：小标题，或人名、谁说的；[touches]、[guess] 只有"一直放在心上的"用：后来哪些事连着它、哪些只是你猜的。
class SelfPart {
  const SelfPart({this.kind = '', this.title = '', required this.text, this.touches = '', this.guess = '', this.personId, this.basis = const []});
  final String kind, title, text, touches, guess;
  final String? personId;
  final List<SelfBasis> basis;

  static SelfPart of(Object? v) {
    final m = (v as Map).cast<String, Object?>();
    return SelfPart(kind: m['kind'] as String? ?? '', title: m['title'] as String? ?? '', text: m['text'] as String, touches: m['touches'] as String? ?? '', guess: m['guess'] as String? ?? '',
        personId: m['person'] as String?, basis: basisOf(m['basis']));
  }

  Map<String, Object?> toJson() => {if (kind.isNotEmpty) 'kind': kind, if (title.isNotEmpty) 'title': title, 'text': text, if (touches.isNotEmpty) 'touches': touches, if (guess.isNotEmpty) 'guess': guess,
        'person': ?personId, 'basis': basisJson(basis)};
}

List<SelfBasis> basisOf(Object? v) =>
    [for (final b in (v as List?) ?? const []) if (b is Map) (card: b['card'] as String?, date: b['date'] as String, quote: b['quote'] as String)];
List<Map<String, Object?>> basisJson(List<SelfBasis> l) => [for (final b in l) {'card': ?b.card, 'date': b.date, 'quote': b.quote}];

/// 你变了什么：以前、现在、转折。
class SelfChange {
  const SelfChange({required this.before, required this.now, required this.turn, this.basis = const []});
  final String before, now, turn;
  final List<SelfBasis> basis;
}

class SelfPortrait {
  const SelfPortrait({required this.month, required this.atUtcMs, required this.now, required this.heavy, required this.traits, required this.withPeople, required this.voices, required this.changes,
      required this.unsure});
  final String month; // YYYY-MM
  final int atUtcMs;
  final SelfPart? now; // 划掉了为空
  final List<SelfPart> heavy, traits, withPeople, voices; // heavy：一直放在心上的事（0.12 起）；voices：title = 谁说的，text = 原话
  final List<SelfChange> changes;
  final List<String> unsure;
}

Future<Set<String>> _struck(Store s) async => {
      for (final r in await s.q('SELECT r.text FROM portrait_revocations r JOIN people p ON p.id = r.person_id AND p.is_self = 1')) r['text'] as String,
    };

/// [month] 不给 = 最近一版；没写过返回 null。
Future<SelfPortrait?> readSelfPortrait(Store s, {String? month}) async {
  final row = (await s.q('SELECT * FROM self_portraits ${month == null ? '' : 'WHERE month = ?'} ORDER BY month DESC LIMIT 1', [?month])).firstOrNull;
  if (row == null) return null;
  final struck = await _struck(s), j = (jsonDecode(row['portrait_json'] as String) as Map).cast<String, Object?>(), now = SelfPart.of(j['now']);
  List<SelfPart> parts(String k) => [for (final x in j[k] as List? ?? const []) if (!struck.contains((x as Map)['text'])) SelfPart.of(x)];
  return SelfPortrait(
    month: row['month'] as String,
    atUtcMs: row['generated_utc_ms'] as int,
    now: struck.contains(now.text) ? null : now,
    heavy: parts('heavy'),
    traits: parts('traits'),
    withPeople: parts('with'),
    voices: parts('voices'),
    changes: [
      for (final c in (j['changes'] as List).cast<Map>())
        if (!struck.contains(c['now'])) SelfChange(before: c['before'] as String, now: c['now'] as String, turn: c['turn'] as String, basis: basisOf(c['basis'])),
    ],
    unsure: [for (final t in (j['unsure'] as List).cast<String>()) if (!struck.contains(t)) t],
  );
}

/// 留着的各月（新的在前）。
Future<List<String>> selfPortraitMonths(Store s) async => [for (final r in await s.q('SELECT month FROM self_portraits ORDER BY month DESC')) r['month'] as String];

/// 依据给人看的样子：卡片删掉的不列；正文校对过、改过，原话对不上了，就给卡片开头那几句。
Future<List<SelfBasis>> shownBasis(Store s, List<SelfBasis> basis) async {
  final ids = {for (final b in basis) ?b.card}.toList();
  final text = {
    if (ids.isNotEmpty)
      for (final r in await s.q('SELECT id, content FROM cards WHERE deleted_utc_ms IS NULL AND id IN (${List.filled(ids.length, '?').join(',')})', ids)) r['id'] as String: r['content'] as String,
  };
  String shown(String card, String quote) {
    final t = text[card]!;
    return t.contains(quote) ? quote : t.length > 60 ? '${t.substring(0, 60)}…' : t;
  }

  final seen = <String>{};
  return [
    for (final b in basis)
      if (b.card == null) b
      else if (text.containsKey(b.card) && seen.add('${b.card}|${b.quote}')) (card: b.card, date: b.date, quote: shown(b.card!, b.quote)),
  ];
}

/// 彻底删除一张卡：自画像和一路走来里从它来的原话一起去掉。在删除的事务里调用。
Future<void> purgeFromSelf(Store s, String cardId) async {
  List<Object?> without(List<Object?> l) => [for (final b in l) if ((b as Map)['card'] != cardId) b];
  Object? strip(Object? v) => switch (v) {
        final Map m => {for (final MapEntry(:key, :value) in m.entries) key as String: key == 'basis' ? without(value as List) : strip(value)},
        final List l => [for (final x in l) strip(x)],
        _ => v,
      };
  for (final r in await s.q("SELECT month, portrait_json FROM self_portraits WHERE instr(portrait_json, ?) > 0", [cardId])) {
    await s.x('UPDATE self_portraits SET portrait_json = ? WHERE month = ?', [jsonEncode(strip(jsonDecode(r['portrait_json'] as String))), r['month']]);
  }
  for (final r in await s.q('SELECT id, basis_json FROM chapters WHERE instr(basis_json, ?) > 0', [cardId])) {
    await s.x('UPDATE chapters SET basis_json = ? WHERE id = ?', [jsonEncode(without(jsonDecode(r['basis_json'] as String) as List)), r['id']]);
  }
}
