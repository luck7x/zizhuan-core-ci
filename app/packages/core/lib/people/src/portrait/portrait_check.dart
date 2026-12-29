// AI 人物画像的输出校验（v4，docs/understand-once-plan.md ③④）：没有"一眼"（first）→ 要返修；单段没有一条合法依据的丢掉。
// "他这个人"每段的依据里至少有一条是他自己做的、说的；段落里写到的别人，得在它引的那几条账里——把别人的事安过来，程序在这里拦下。
// "只是你猜的"要有账上的猜测撑着；"站在他那边"只有账上有他自己说过的话才留。★ 的事没写到、栏目写漏了：列出来返修一次（[wants]），返修过还这样就算了。
// thinking 是模型的草稿，不存。编号换成卡片 id，用户自己的话（u1、n1）存成原话和日期；正文里漏出来的编号去掉。
import 'dart:convert' show jsonEncode;

import '../network/ledger.dart' show ledgerMe;
import 'portrait_input.dart';
import 'portrait_proof.dart' show portraitDrafts;

const _code = r'(?<![A-Za-z0-9])(?:[cCfF](?:\d{2}|[01]\d{2})|[uU]\d{1,2})(?![A-Za-z0-9])', _more = '(?:\\s*(?:[、,，;；/和与及到至~-]|\\s)\\s*$_code)*';
final _bracketed = RegExp('\\s*[（(\\[【]\\s*(?:依据|参见|见|如|来自)?\\s*[:：]?\\s*$_code$_more\\s*(?:等)?\\s*[）)\\]】]');
final _bare = RegExp('\\s*$_code($_more)\\s*');

/// 去掉正文里的依据编号（c01、u2……）：那是给模型标依据用的，用户看不懂（2026-12-27 用户报的）。依据另存，界面上能点开看。
/// 括号里的整个去掉；写进句子的换成"那条记录""那几条记录"。
String withoutCodes(String text) => text.replaceAll(_bracketed, '').replaceAllMapped(_bare, (m) => m[1]!.isEmpty ? '那条记录' : '那几条记录').trim();

final _group = RegExp(r'\s*[（(\[【]\s*([cfnumCFNUM]\d{1,3}(?:\s*[、,，;；/]\s*[cfnumCFNUM]\d{1,3})*)\s*[）)\]】]');
final _ownKey = RegExp(r'\s*(?<![A-Za-z0-9])([nmNM]\d{1,3})(?![A-Za-z0-9])\s*');

/// 卡片里标"他"指谁的〔程野〕（模型有时连着抄进正文）。
final _whoMark = RegExp('〔[^〕]*〕');

/// 再去掉看法和条目的编号（n1、m12）、〔〕标注：别处也可能是正经字（N95、M4），所以只去这次输入里真有的（[keys]）。
String withoutKeys(String text, Set<String> keys) => withoutCodes(text.replaceAll(_whoMark, '').replaceAllMapped(_group,
        (m) => RegExp(r'[a-zA-Z]\d+').allMatches(m[1]!).every((k) => keys.contains(k[0]!.toLowerCase())) ? '' : m[0]!))
    .replaceAllMapped(_ownKey, (m) => keys.contains(m[1]!.toLowerCase()) ? '' : m[0]!)
    .replaceAll(_ledgerTalk, '')
    .tidy()
    .trim();

/// "账上没有他说过"这样的半句：读的人不知道有这本账，提示词和校对都拦过，漏下的在这里去掉。只认"账上写着 / 没有他……""账里只写到……"，不碰"账上没钱"。
final _ledgerTalk = RegExp('[^，。！？；\\n]*(?:账|材料)[上里](?:也|都|只|并|还|根本|其实)*(?:没有?(?:他|她|写|记|说|提|看)|看不出|写着|提到|写到|记着)[^，。！？；\\n]*');

extension TidyText on String {
  /// 去掉半句以后理顺标点：开头的、句号后面多出来的去掉，"，。"变"。"。
  String tidy() => replaceFirst(RegExp('^[，、。；：]+'), '')
      .replaceAllMapped(RegExp('([。！？；])[，、；：。]+'), (m) => m[1]!)
      .replaceAllMapped(RegExp('[，、；：]+([。！？])'), (m) => m[1]!)
      .replaceAllMapped(RegExp('([，、])[，、]+'), (m) => m[1]!)
      .once();

  /// 一段里又说了一遍的句子去掉（校对补句子时会重复）：字面大半一样的算同一句，留先出现的。
  String once() {
    final kept = <String>[], seen = <Set<String>>[];
    for (final m in RegExp('[^。！？\\n]*[。！？\\n]+|[^。！？\\n]+\$').allMatches(this)) {
      final t = m[0]!.replaceAll(RegExp('[\\s，。、；：！？“”「」]'), ''), g = {for (var i = 0; i + 1 < t.length; i++) t.substring(i, i + 2)};
      if (g.length >= 12 && seen.any((x) => g.intersection(x).length >= g.length * .8)) continue;
      kept.add(m[0]!);
      seen.add(g);
    }
    return kept.join();
  }
}

/// 最重的事写得让人看不懂的两种：开头就是"这些事"，没说是什么事；把几天的事写成了"同一天"。[dates]：引的那几条各是哪天。
List<String> muddles(String title, String text, Iterable<String> dates) => [
      if (RegExp('^(?:这些事|这件事|那件事|这事|那事|那次)').hasMatch(text)) '「$title」开头没说是什么事：第一句先写清谁做了什么、你怎么知道的',
      if (RegExp('同一天|当天|这天又|那天又').hasMatch(text) && dates.toSet().length > 1) '「$title」把 ${(dates.toSet().toList()..sort()).join('、')} 的事写成了同一天：不是一件事就拆开，是一件事就写清各是哪天',
    ];

/// 最重的排前面（按引的账里最高的分量；一样重的照模型给的次序）。提示词写了也常不照做：真实自画像里最重的那件排在散光和域名后面。
List<T> heaviestFirst<T>(List<(T, List<int>)> items) {
  int top((T, List<int>) x) => x.$2.fold(0, (a, b) => a > b ? a : b);
  final order = [for (final (i, x) in items.indexed) (i, x)]..sort((a, b) => top(a.$2) != top(b.$2) ? top(b.$2) - top(a.$2) : a.$1 - b.$1);
  return [for (final (_, x) in order) x.$1];
}

/// "这次多看出来的"里说自己怎么改稿子的话（"上一版写成了……，这次删掉了"）：读的人看不懂，不要。
final _backstage = RegExp('上一版|上次写|这次(?:删|改|写)|删掉|账[上里]');

/// 猜的那一栏只留真的在猜的话："怎么想的没写"这种不要。
String realGuess(String t) => RegExp('没写|没记|没提|没说').hasMatch(t) && !RegExp('猜|估计|觉得|怀疑|可能|大概|应该|好像|像是|以为').hasMatch(t) ? '' : t;

/// 有的中转不强制模型按格式交（2026-12-27 实测：四段都没写依据、后面几栏干脆没写）：照 [schema] 查缺的、类型不对的，返修时告诉它。草稿不查。
List<String> schemaGaps(Object? raw, Map<String, dynamic> schema, {String at = ''}) {
  final ok = switch (schema['type']) { 'object' => raw is Map, 'array' => raw is List, 'string' => raw is String, _ => true };
  if (!ok) return ['${at.isEmpty ? '顶层' : at.trim()} 应是${const {'object': '一个对象', 'array': '数组', 'string': '文字'}[schema['type']]}'];
  return [
    if (raw is Map)
      for (final k in (schema['required'] as List? ?? const []).cast<String>())
        if (!portraitDrafts.contains(k))
          if (!raw.containsKey(k)) '$at缺少 $k' else ...schemaGaps(raw[k], ((schema['properties'] as Map)[k] as Map).cast<String, dynamic>(), at: '$at$k '),
    if (raw is List)
      for (final (i, x) in raw.indexed) ...schemaGaps(x, (schema['items'] as Map).cast<String, dynamic>(), at: '$at第 ${i + 1} 条'),
  ];
}

typedef PortraitCheck = ({Map<String, Object?>? portrait, List<String> structural, List<String> wants, List<String> dropped});

PortraitCheck checkPortrait(Object? raw, PortraitInput input, {Set<String> revoked = const {}}) {
  if (raw is! Map) return (portrait: null, structural: const ['顶层应是一个 JSON 对象'], wants: const [], dropped: const []);
  final dropped = <String>[], strangers = <String>[], keys = input.keys, short = input.level != PortraitLevel.full;
  String text(Object? v) => v is String ? withoutKeys(v, keys) : '';
  List<String> from(Object? v) => {for (final k in v is List ? v : const []) if (k is String && keys.contains(k.trim())) k.trim()}.toList()..sort();
  Map<String, Object?> basis(List<String> ks) => {
        'cards': {for (final k in ks) ?input.events[k]?.cardId}.toList(),
        if ([for (final k in ks) ?input.words[k]] case final said when said.isNotEmpty) 'said': [for (final w in said) {'text': w.text, 'date': w.date, 'mine': w.mine}],
      };
  bool struck(String t) => t.isEmpty || revoked.contains(t);

  /// 正文里写到、引的那几条账里却没有的人。
  List<String> foreign(String t, List<String> ks) {
    final sources = [for (final k in ks) ...[?input.events[k]?.all, ?input.words[k]?.text]].join('\n'), ids = {for (final k in ks) ...[...?input.events[k]?.who, ...?input.events[k]?.to]};
    return [for (final MapEntry(key: name, value: id) in input.names.entries) if (name.length >= 2 && t.contains(name) && !ids.contains(id) && !sources.contains(name)) name];
  }

  /// 一段：正文 + 依据；没有正文、划掉过、一条依据都没有、写进了别人的返回 null。
  Map<String, Object?>? part(Object? v, String where, {bool needs = true, bool names = true, Map<String, Object?> more = const {}}) {
    if (v is! Map) return null;
    final t = text(v['text']), ks = from(v['from']);
    if (struck(t)) return null;
    if (needs && ks.isEmpty) {
      dropped.add('$where 没有依据：$t');
      return null;
    }
    if (names && ks.isNotEmpty) {
      if (foreign(t, ks) case final who when who.isNotEmpty) {
        strangers.add('$where「${t.length > 30 ? '${t.substring(0, 30)}…' : t}」写到了${who.join('、')}，它的 from 里却没有和 TA 有关的事：换对依据，或者删掉不是${input.name}做的部分');
        return null;
      }
    }
    return {...more, 'text': t, ...basis(ks)};
  }

  List<Map> maps(Object? v) => [for (final x in v is List ? v : const []) if (x is Map) x];
  final deeds = {for (final MapEntry(:key, :value) in input.events.entries) if (value.who.contains(input.personId) && value.known != '我猜') key, ...input.words.keys};
  final first = part(raw['first'], '一眼', needs: false);
  final heavy = <(Map<String, Object?>, List<int>)>[], muddled = <String>[];
  for (final e in maps(raw['heavy'])) {
    final ks = from(e['from']), title = text(e['title']);
    if (ks.isNotEmpty && ks.every((k) => (input.events[k]?.weight ?? 5) < 3)) continue; // 都是小事：不算最要紧的
    if (ks.isNotEmpty && !ks.any((k) => input.events[k]?.involves(input.personId) ?? true)) {
      dropped.add('最重的事「$title」引的几条里${input.name}都只是被提到，不是你们之间的事：删掉，别处也不用写');
      continue;
    }
    muddled.addAll(muddles(title, text(e['text']), [for (final k in ks) ?input.events[k]?.date]));
    final guess = ks.any((k) => input.events[k]?.guessed ?? false) ? realGuess(text(e['guess'])) : '';
    if (part(e, '最重的事', more: {'title': title, if (guess.isNotEmpty) 'guess': guess}) case final x? when title.isNotEmpty && heavy.length < 4) heavy.add(({...x}, [for (final k in ks) input.events[k]?.weight ?? 0]));
  }
  final person = <Map<String, Object?>>[];
  for (final e in maps(raw['person'])) {
    final title = text(e['title']), ks = from(e['from']);
    if (deeds.isNotEmpty && !ks.any(deeds.contains)) {
      dropped.add('"他这个人"这段引的都不是${input.name}自己做的、说的：$title');
      continue;
    }
    if (part(e, '他这个人', more: {'title': title}) case final x? when title.isNotEmpty && person.length < (short ? 2 : 4)) person.add(x);
  }
  final us = raw['us'], eyes = raw['eyes'], usText = part(us, '你和他', needs: false);
  // "别人嘴里"：引的那几条里得真有别人（不是你、也不是 TA）说过话
  bool told(Object? v) => v is Map && from(v['from']).any((k) {
        final e = input.events[k];
        return e != null && (e.teller.isNotEmpty && e.teller != input.name || e.text.contains('说') && e.who.any((x) => x != ledgerMe && x != input.personId));
      });
  final eye = {
    if (eyes is Map)
      for (final k in short ? const ['yours'] : const ['yours', 'others', 'facts', 'why'])
        if (k != 'others' || told(eyes[k])) k: ?part(eyes[k], k, needs: false),
  };
  final structural = [
    if (first == null) 'first.text 不能为空（一眼认出 TA 的一个画面），写到的人要在它的 from 里',
    if (raw['words'] is! List) '缺少 words 或不是数组',
    // 材料够写却一段都没留下（多半是没写依据）：不能发布一份空壳。用户划掉过的不算
    if (person.isEmpty && heavy.isEmpty && !maps(raw['person']).any((e) => revoked.contains(text(e['text'])))) 'person 至少写一段，每段都要有 title、text 和 from（依据的编号，至少一条是${input.name}自己做过或说过的）',
  ];
  // ★ 的事：在哪一栏引到都算
  final used = {for (final m in RegExp(r'"([fnu]\d{1,3})"').allMatches(jsonEncode({...raw}..remove('his_side')))) m[1]!};
  final wants = [
    ...strangers,
    ...muddled,
    if ([for (final MapEntry(:key, :value) in input.events.entries) if (value.heavy && value.involves(input.personId) && !used.contains(key)) '$key（${value.text.length > 24 ? '${value.text.substring(0, 24)}…' : value.text}）'] case final l when l.isNotEmpty)
      '这几件 ★ 的事还没写到，写进 heavy（同一件事合成一条，from 都列上）：${l.join('、')}',
  ];
  if (structural.isNotEmpty) return (portrait: null, structural: structural, wants: wants, dropped: dropped);
  List<String> lines(Object? v, {int max = 9}) => {for (final x in v is List ? v : const []) if (text(x) case final t when !struck(t)) t}.take(max).toList();
  // 站在他那边：他自己说过的才算
  final his = raw['his_side'] is Map ? raw['his_side'] as Map : const {}, side = from(his['from']).any((k) {
    final e = input.events[k];
    return e == null ? input.words.containsKey(k) : e.teller == input.name || e.who.contains(input.personId) && (e.kind == 'said' || e.text.contains('说'));
  });
  return (
    portrait: {
      'v': 4,
      'level': input.level.name,
      'own': input.own,
      'seen': input.revisions,
      'events': [for (final e in input.events.values) e.text],
      'words': [for (final w in lines(raw['words'])) if (w.length <= 8) w].take(5).toList(),
      'first': first,
      'heavy': heaviestFirst(heavy),
      'person': person,
      'faces': [
        if (!short)
          for (final e in maps(raw['faces']))
            if (text(e['who']).replaceFirst(RegExp(r'[（(].*$'), '').trim() case final who) // "孟书遥（他小姨）"也认
              if (input.names[who] case final id?) ?part(e, '在别人面前', more: {'who': who, 'id': id}),
      ],
      'us': {
        'path': [if (!short) for (final e in maps(us is Map ? us['path'] : null)) ?part(e, '走到今天', names: false)],
        ...?usText,
      },
      'eyes': eye,
      'his_side': !short && side && !struck(text(his['text'])) ? text(his['text']) : '',
      'unseen': lines(raw['unseen'], max: 3),
      'changed': input.again ? [for (final x in lines(raw['changed'])) if (!_backstage.hasMatch(x)) x].take(3).toList() : const [],
    },
    structural: const [],
    wants: wants,
    dropped: [...dropped, ...strangers, ...muddled],
  );
}

/// 材料太少（两件事以下）：不请求模型，照账上的原样列出来——一个字都不会编。
Map<String, Object?> plainPortrait(PortraitInput input) => {
      'v': 4,
      'level': PortraitLevel.card.name,
      'own': input.own,
      'seen': input.revisions,
      'words': const [],
      'first': null,
      'events': [
        for (final e in input.events.values)
          {
            'text': e.text,
            'date': e.date,
            'cards': [e.cardId],
            if ([for (final f in e.feel) if (f.said) f.word].join('、') case final f when f.isNotEmpty) 'feel': f,
            if (e.known == '我猜' ? e.text : e.guess case final g when g.isNotEmpty && g != e.text) 'guess': g,
          },
      ],
    };
