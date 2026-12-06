// 想法任务输出的校验与归并（docs/thoughts-plan.md §4 发布、§5 T4b；ai-roles-plan §3.2、§3.3）。纯函数，不读写数据库。
// 校验：只用快照里的小句表查位置；编号按快照顺序比较（c1.2 与 c1.10 不按字符串比）；丢弃不存在、跨卡、倒序、与已保留段重叠的；
// 每卡最多留 2 段；正文 = 原文截取、首尾空白收紧（位置跟着收紧）；收紧后覆盖整卡全部非空白字符的记为整卡。
// 挂大事：卡片与大事编号都在快照里才留，去重。sonnet-5 经中转会把数组写成 JSON 字符串（ai-roles §8.3）：先解码再校验；缺 links 当没有。
// 归并：对应键 = 卡片 + 片段哈希 + 起止位置（同卡重复文字靠位置区分）；被拒的、已收的不再出现；没再找到的旧 open 候选失效。
import 'dart:convert';

import '../../../infra/src/ai/json_schema.dart' show schemaErrors;
import '../../../infra/src/db/store.dart';
import '../ai/day_thoughts_assets.dart';
import '../commands/thoughts.dart' show coversWholeCard, thoughtTextHash;
import 'day_thoughts_input.dart';

typedef ThoughtSpan = ({String cardId, int cardRevision, int start, int end, String text, bool whole});

typedef ThoughtLink = ({String cardId, int cardRevision, String eventId});

/// [structural] 非空 = 结构不对（不是对象、缺字段、类型错），可以拿去返修一次；[dropped] 是逐条丢掉的原因（不返修）。
typedef DayThoughtsCheck = ({List<ThoughtSpan> kept, List<ThoughtLink> links, List<String> dropped, List<String> structural});

Object? _unstring(Object? raw) {
  if (raw is! Map) return raw;
  final m = Map<String, Object?>.from(raw);
  for (final k in const ['thoughts', 'links']) {
    if (m[k] case final String text) {
      try {
        m[k] = jsonDecode(text);
      } on FormatException {
        // 解不开：留给 schema 报结构错误
      }
    }
  }
  m.putIfAbsent('links', () => const []);
  return m;
}

final _space = RegExp(r'\s');

DayThoughtsCheck checkDayThoughts(Object? raw, ThoughtDayInput input) {
  raw = _unstring(raw);
  final structural = schemaErrors(raw, dayThoughtsSchema);
  if (structural.isNotEmpty) return (kept: const [], links: const [], dropped: const [], structural: structural);
  final kept = <ThoughtSpan>[], dropped = <String>[], perCard = <String, List<(int, int)>>{};
  for (final t in ((raw as Map)['thoughts'] as List).cast<Map>()) {
    final from = input.clauseById[t['from']], to = input.clauseById[t['to']];
    final label = '${t['from']}–${t['to']}';
    if (from == null || to == null) {
      dropped.add('编号不存在 $label');
      continue;
    }
    if (from.cardKey != to.cardKey) {
      dropped.add('跨卡片 $label');
      continue;
    }
    if (input.clauseOrder[from.id]! > input.clauseOrder[to.id]!) {
      dropped.add('倒序 $label');
      continue;
    }
    final card = input.cardByKey[from.cardKey]!, text = card.text;
    var a = from.start, b = to.end;
    while (a < b && _space.hasMatch(text[a])) {
      a++;
    }
    while (b > a && _space.hasMatch(text[b - 1])) {
      b--;
    }
    if (a == b) {
      dropped.add('空白 $label');
      continue;
    }
    final spans = perCard.putIfAbsent(card.id, () => []);
    if (spans.any((s) => s.$1 < b && a < s.$2)) {
      dropped.add('重叠 $label');
      continue;
    }
    if (spans.length >= 2) {
      dropped.add('超过每卡 2 段 $label');
      continue;
    }
    spans.add((a, b));
    kept.add((cardId: card.id, cardRevision: card.revision, start: a, end: b, text: text.substring(a, b), whole: coversWholeCard(text, a, b)));
  }
  final links = <ThoughtLink>[];
  for (final l in (raw['links'] as List).cast<Map>()) {
    final card = input.cardByKey[l['card']], event = input.eventByKey[l['event']];
    if (card == null || event == null) {
      dropped.add('挂大事编号不存在 ${l['card']}→${l['event']}');
    } else if (!links.any((x) => x.cardId == card.id && x.eventId == event.id)) {
      links.add((cardId: card.id, cardRevision: card.revision, eventId: event.id));
    }
  }
  return (kept: kept, links: links, dropped: dropped, structural: const []);
}

/// 归并结果：要新建的候选、原样保留的 open 候选、要转失效的旧 open 候选。
typedef DayThoughtsMerge = ({List<ThoughtSpan> create, List<String> keep, List<String> invalidate});

/// [existing]：这一天各张来源卡上的全部候选（任何状态）；[rejected]：生效的拒绝 (card_id, text_hash)；
/// [saved]：来源是这些卡片、未删除的想法（手动划的与收下的）的 (card_id, card_revision, start, end, origin_text)。
/// 已收 / 已存的来源：同一来源版本按位置重叠算；来源卡后来改过（改了别处、前面插了字，版本号变了）按原文对应——
/// 新找到的片段与已收的原文相同或互相包含就不再提示（位置不再可比）。
DayThoughtsMerge mergeDayThoughts(List<ThoughtSpan> found, ThoughtDayInput input, {required List<Row> existing,
    required Set<(String, String)> rejected, required List<(String, int, int, int, String)> saved}) {
  final revision = {for (final c in input.cards) c.id: c.revision};
  final create = <ThoughtSpan>[], keep = <String>{};
  for (final f in found) {
    final hash = thoughtTextHash(f.text);
    if (rejected.contains((f.cardId, hash))) continue;
    final same = existing.where((c) => c['card_id'] == f.cardId && c['card_revision'] == f.cardRevision && c['span_start'] == f.start &&
        c['span_end'] == f.end && c['text_hash'] == hash);
    if (same.any((c) => c['state'] == 'accepted' || c['state'] == 'rejected')) continue; // 终态：不重新出现
    final open = same.where((c) => c['state'] == 'open').firstOrNull;
    if (open != null) {
      keep.add(open['id'] as String); // 对应上了：保留 id 与 first_seen
      continue;
    }
    final t = f.text.trim();
    bool sameText(String o) => o.trim().isNotEmpty && (o.trim().contains(t) || t.contains(o.trim()));
    // 与已存的想法重叠：显示"已收"，不再提示
    if (saved.any((v) => v.$1 == f.cardId && (v.$2 == f.cardRevision ? v.$3 < f.end && f.start < v.$4 : sameText(v.$5)))) continue;
    if (existing.any((c) => c['card_id'] == f.cardId && c['state'] == 'accepted' &&
        (c['card_revision'] == f.cardRevision
            ? (c['span_start'] as int) < f.end && f.start < (c['span_end'] as int)
            : c['text_hash'] == hash))) {
      continue;
    }
    create.add(f);
  }
  final invalidate = [
    for (final c in existing)
      if (c['state'] == 'open' && revision.containsKey(c['card_id']) && !keep.contains(c['id'])) c['id'] as String,
  ];
  return (create: create, keep: keep.toList(), invalidate: invalidate);
}
