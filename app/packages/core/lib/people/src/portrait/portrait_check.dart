// AI 人物画像的输出校验（v3，docs/autobiography-plan.md §5、§7.3 A）：没有"一眼"（first）→ 要返修；单段没有一条合法依据的丢掉。
// "他这个人"每段的依据里至少有一条来自"他做过的、自己说的"（sorted 的 did / said）：只有用户的感受撑着的，不能写成他这个人。
// sorted、thinking 是模型的草稿，不存。卡片编号换成卡片 id，用户自己的话（u1、n1）存成原话和日期；正文里漏出来的编号去掉。
import 'portrait_input.dart';
import 'portrait_proof.dart' show portraitDrafts;

const _code = r'(?<![A-Za-z0-9])(?:[cC](?:\d{2}|[01]\d{2})|[uU]\d{1,2})(?![A-Za-z0-9])', _more = '(?:\\s*(?:[、,，;；/和与及到至~-]|\\s)\\s*$_code)*';
final _bracketed = RegExp('\\s*[（(\\[【]\\s*(?:依据|参见|见|如|来自)?\\s*[:：]?\\s*$_code$_more\\s*(?:等)?\\s*[）)\\]】]');
final _bare = RegExp('\\s*$_code($_more)\\s*');

/// 去掉正文里的依据编号（c01、u2……）：那是给模型标依据用的，用户看不懂（2026-12-27 用户报的）。依据另存，界面上能点开看。
/// 括号里的整个去掉；写进句子的换成"那条记录""那几条记录"。
String withoutCodes(String text) => text.replaceAll(_bracketed, '').replaceAllMapped(_bare, (m) => m[1]!.isEmpty ? '那条记录' : '那几条记录').trim();

final _group = RegExp(r'\s*[（(\[【]\s*([cnumCNUM]\d{1,3}(?:\s*[、,，;；/]\s*[cnumCNUM]\d{1,3})*)\s*[）)\]】]');
final _ownKey = RegExp(r'\s*(?<![A-Za-z0-9])([nmNM]\d{1,3})(?![A-Za-z0-9])\s*');

/// 卡片里标"他"指谁的〔程野〕（模型有时连着抄进正文）。
final _whoMark = RegExp('〔[^〕]*〕');

/// 再去掉看法和条目的编号（n1、m12）、〔〕标注：别处也可能是正经字（N95、M4），所以只去这次输入里真有的（[keys]）。
String withoutKeys(String text, Set<String> keys) => withoutCodes(text.replaceAll(_whoMark, '').replaceAllMapped(_group,
        (m) => RegExp(r'[a-zA-Z]\d+').allMatches(m[1]!).every((k) => keys.contains(k[0]!.toLowerCase())) ? '' : m[0]!))
    .replaceAllMapped(_ownKey, (m) => keys.contains(m[1]!.toLowerCase()) ? '' : m[0]!)
    .trim();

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

({Map<String, Object?>? portrait, List<String> structural, List<String> dropped}) checkPortrait(Object? raw, PortraitInput input, {Set<String> revoked = const {}}) {
  if (raw is! Map) return (portrait: null, structural: const ['顶层应是一个 JSON 对象'], dropped: const []);
  final dropped = <String>[], keys = input.keys;
  String text(Object? v) => v is String ? withoutKeys(v, keys) : '';
  List<String> from(Object? v) => {for (final k in v is List ? v : const []) if (k is String && keys.contains(k.trim())) k.trim()}.toList()..sort();
  Map<String, Object?> basis(List<String> ks) => {
        'cards': [for (final k in ks) ?input.cardIds[k]],
        if ([for (final k in ks) ?input.words[k]] case final said when said.isNotEmpty) 'said': [for (final w in said) {'text': w.text, 'date': w.date, 'mine': w.mine}],
      };
  bool struck(String t) => t.isEmpty || revoked.contains(t);
  /// 一段：正文 + 依据；没有正文、划掉过、（要求依据时）一条依据都没有的返回 null。
  Map<String, Object?>? part(Object? v, String where, {bool needs = true, Map<String, Object?> more = const {}}) {
    if (v is! Map) return null;
    final t = text(v['text']), ks = from(v['from']);
    if (struck(t)) return null;
    if (needs && ks.isEmpty) {
      dropped.add('$where 没有依据：$t');
      return null;
    }
    return {...more, 'text': t, ...basis(ks)};
  }

  List<Map> maps(Object? v) => [for (final x in v is List ? v : const []) if (x is Map) x];
  final sorted = raw['sorted'], deeds = {if (sorted is Map) for (final k in const ['did', 'said']) for (final e in maps(sorted[k])) ...from(e['from'])};
  final first = part(raw['first'], '一眼', needs: false);
  final person = <Map<String, Object?>>[];
  for (final e in maps(raw['person'])) {
    final title = text(e['title']), ks = from(e['from']);
    if (deeds.isNotEmpty && !ks.any(deeds.contains)) {
      dropped.add('"他这个人"这段只有你的感受撑着：$title');
      continue;
    }
    if (part(e, '他这个人', more: {'title': title}) case final x? when title.isNotEmpty) person.add(x);
  }
  final us = raw['us'], eyes = raw['eyes'];
  final usText = part(us, '你和他', needs: false);
  final eye = {
    if (eyes is Map)
      for (final k in const ['yours', 'others', 'facts', 'why']) k: ?part(eyes[k], k, needs: false),
  };
  final structural = [
    if (first == null) 'first.text 不能为空（一眼认出 TA 的一个画面）',
    if (raw['words'] is! List) '缺少 words 或不是数组',
    // 材料够写却一段都没留下（多半是没写依据）：不能发布一份空壳。用户划掉过的不算
    if (input.cardIds.length >= 3 && person.isEmpty && !maps(raw['person']).any((e) => revoked.contains(text(e['text'])))) 'person 至少写两段，每段都要有 title、text 和 from（依据的编号，至少一条来自他做过或说过的）',
  ];
  if (structural.isNotEmpty) return (portrait: null, structural: structural, dropped: dropped);
  List<String> lines(Object? v, {int max = 9}) => {for (final x in v is List ? v : const []) if (text(x) case final t when !struck(t)) t}.take(max).toList();
  final his = text(raw['his_side'] is Map ? (raw['his_side'] as Map)['text'] : raw['his_side']);
  return (
    portrait: {
      'v': 3,
      'own': input.own,
      'seen': input.revisions,
      'words': [for (final w in lines(raw['words'])) if (w.length <= 8) w].take(5).toList(),
      'first': first,
      'person': person,
      'faces': [
        for (final e in maps(raw['faces']))
          if (text(e['who']).replaceFirst(RegExp(r'[（(].*$'), '').trim() case final who) // "孟书遥（他小姨）"也认
            if (input.names[who] case final id?) ?part(e, '在别人面前', more: {'who': who, 'id': id}),
      ],
      'us': {
        'path': [for (final e in maps(us is Map ? us['path'] : null)) ?part(e, '走到今天')],
        ...?usText,
      },
      'eyes': eye,
      'his_side': struck(his) ? '' : his,
      'unseen': lines(raw['unseen'], max: 3),
      'changed': input.again ? lines(raw['changed'], max: 3) : const [],
    },
    structural: const [],
    dropped: dropped,
  );
}
