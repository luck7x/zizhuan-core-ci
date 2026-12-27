// 按天认人的输出校验与位置计算（docs/extraction-retire-plan.md §3.3、§3.5），纯函数；实验的计分脚本（lab/people-exp/score_people.py）按同样的思路处理。
import '../../../base/src/text/spans.dart';
import '../projection/person_input.dart';
import 'identity.dart';
import 'model_refs.dart';

/// 一批的结构检查。[fatal] 非空 = 整份不能用；[missing] = 没有输出的编号；[cards] = 各编号的原始条目（字段齐全，内容还没核对原文）。
typedef DayPeopleReply = ({List<String> fatal, List<String> missing, Map<String, List<Map>> cards});

/// v3（docs/person-knowledge-plan.md §2）：[persons] 是人物档案的编号 → 人物 id。每条都要有 kind；只有 known、new 算人
/// （其余：泛称、公众人物、AI 或产品、不是人，由代码丢掉，不再弹"新人物"），known 的编号换成人物 id 记在 hint 里（编号对不上就不记）。
/// v4（docs/autobiography-plan.md §7.1）：known 的写法是听错的时，should_be 是这里本来该写的字、sure 是有多确定；没听错的不带这两项。
/// 改不改由 proof/name_fixes.dart 定；这两项写得不对不算不合格，当作没听错。
const dayPeopleKinds = {'known', 'new', 'generic', 'public', 'ai_or_product', 'not_person'};
const dayPeopleSure = {'certain', 'likely', 'unsure'};

DayPeopleReply checkDayPeople(Object? raw, List<String> ids, {required Map<String, String> persons}) {
  final fatal = <String>[], cards = <String, List<Map>>{};
  if (raw is! Map || raw['cards'] is! List) return (fatal: const ['cards 必须是数组'], missing: ids, cards: cards);
  for (final c in raw['cards'] as List) {
    if (c is! Map || c['card'] is! String || c['people'] is! List) {
      fatal.add('每张卡都要有 card 和 people，people 必须是数组');
      continue;
    }
    final id = c['card'] as String;
    if (!ids.contains(id)) {
      fatal.add('$id 不是输入里的卡片编号');
      continue;
    }
    if (cards.containsKey(id)) {
      fatal.add('$id 出现了两次');
      continue;
    }
    final people = cards[id] = [];
    for (final p in c['people'] as List) {
      if (p is! Map || p['name'] is! String || p['note'] is! String || !const {'with', 'mentioned'}.contains(p['role'])) {
        fatal.add('$id 里有一条缺 name / note，或 role 不是 with / mentioned');
      } else if (!dayPeopleKinds.contains(p['kind'])) {
        fatal.add('$id 里有一条的 kind 不是 ${dayPeopleKinds.join(' / ')}');
      } else if (p['kind'] == 'known' || p['kind'] == 'new') {
        final hint = p['kind'] == 'known' ? persons[refOf(p['person'])] : null, should = p['should_be'];
        people.add({'name': p['name'], 'note': p['note'], 'role': p['role'], 'hint': ?hint,
          if (hint != null && p['heard_wrong'] == true && should is String && should.trim().isNotEmpty && dayPeopleSure.contains(p['sure']))
            ...{'should_be': should.trim(), 'sure': p['sure']}});
      }
    }
  }
  return (fatal: fatal, missing: [for (final id in ids) if (!cards.containsKey(id)) id], cards: cards);
}

/// 一张卡里认出的一个称呼（写法已核对原文、位置已算好）。[role] 用人物结果的写法：participant / mentioned。
/// hint：模型对到的档案里的人（人物 id，空 = 没有）；shouldBe：听错了，这里本来该写的字（空 = 没听错），sure 是有多确定；
/// reason：模型的说明原样（给用户看的理由；note 规范化过，用来算待确认键）。
typedef FoundPerson = ({String name, String note, String role, List<(int, int)> spans, String hint, String shouldBe, String sure, String reason});

/// 核对一张卡的条目：不在原文里的、空的、"我"和代词丢弃；规范化后相同的称呼合成一条（有一条是 with 就算在场，
/// 非空说明都相同才保留：代码分不清每一处指谁，拆成两条会得到两个定位相同、改不了的对象）；
/// 位置从长到短找，和已占的位置重叠就不算（"林晓萌"里的"晓萌"），一处都没有的丢弃。结果按第一处位置排。
({List<FoundPerson> people, List<String> dropped}) resolveDayPeople(String text, List<Map> raw) {
  final merged = <String, ({List<String> names, Set<String> notes, bool together, String hint, String shouldBe, String sure, String reason})>{}, dropped = <String>[];
  for (final p in raw) {
    final name = (p['name'] as String).trim(), key = normalizePersonText(name);
    if (key.isEmpty || isSelfOrPronoun(name) || locateNth(text, name, 1) == null) {
      dropped.add(name);
      continue;
    }
    final note = normalizePersonText(p['note'] as String), old = merged[key];
    final hint = p['hint'] is String ? (p['hint'] as String).trim() : '', first = (old?.hint ?? '').isNotEmpty; // 同一写法几条对到不同的人时取第一条（代码分不清每一处指谁）
    merged[key] = (
      names: [...?old?.names, if (!(old?.names.contains(name) ?? false)) name],
      notes: {...?old?.notes, if (note.isNotEmpty) note},
      together: (old?.together ?? false) || p['role'] == 'with',
      hint: first ? old!.hint : hint,
      shouldBe: first ? old!.shouldBe : p['should_be'] as String? ?? '',
      sure: first ? old!.sure : p['sure'] as String? ?? '',
      reason: first ? old!.reason : (p['note'] as String).trim(),
    );
  }
  // 每种写法单独找位置（同一个称呼可能有全角、半角两种写法）；长的先占位，长度相同按写法排，结果与模型输出的顺序无关
  final written = [for (final e in merged.entries) for (final name in e.value.names) (key: e.key, name: name)]
    ..sort((a, b) => a.name.length != b.name.length ? b.name.length - a.name.length : a.name.compareTo(b.name));
  final taken = <(int, int)>[], spans = <String, List<(int, int)>>{};
  for (final w in written) {
    for (var n = 1;; n++) {
      final at = locateNth(text, w.name, n);
      if (at == null) break;
      if (taken.any((t) => at.$1 < t.$2 && t.$1 < at.$2)) continue;
      taken.add(at);
      (spans[w.key] ??= []).add(at);
    }
  }
  final people = <FoundPerson>[];
  for (final MapEntry(:key, value: m) in merged.entries) {
    final found = spans[key];
    if (found == null) {
      dropped.add(m.names.first);
      continue;
    }
    found.sort((a, b) => a.$1 - b.$1);
    people.add((
      name: text.substring(found.first.$1, found.first.$2),
      note: m.notes.length == 1 ? m.notes.single : '',
      role: m.together ? 'participant' : 'mentioned',
      spans: found,
      hint: m.hint,
      shouldBe: m.shouldBe,
      sure: m.sure,
      reason: m.reason,
    ));
  }
  people.sort((a, b) => a.spans.first.$1 - b.spans.first.$1);
  return (people: people, dropped: dropped);
}

/// 认人输入：整卡一段，每个称呼一条提及（带它的全部位置）。
CardPersonInput dayPeopleInput(String text, List<FoundPerson> people) => CardPersonInput(
      segmentTexts: [text],
      refs: [for (final (i, p) in people.indexed) PersonRef('p${i + 1}', p.name, p.note, p.hint)],
      occurrences: [for (final (i, p) in people.indexed) PersonOccurrence.mention('p${i + 1}', 0, p.role, p.spans)],
    );
