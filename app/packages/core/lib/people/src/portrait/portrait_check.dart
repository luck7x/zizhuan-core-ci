// AI 人物画像的输出校验（2026-12-14，照实验的 check_portrait）：缺顶层字段、类型不对、或没有一条带合法卡片编号的分析 → 要返修；
// 单条分析或标签的编号都不在输入里、枚举不对 → 丢掉这一条。卡片编号换成卡片 id 存。
// 把握度在本地按依据卡片的张数与时间跨度算，不用模型自报的（报告 023 §4）：1 张低，2–3 张中，4 张以上或 3 张跨 30 天以上高；
// 情绪稳定这类旁观者难看准的最多给"中"。
// 2026-12-19（docs/person-views-plan.md §4）：也可以用你在聊天里说的（u1、u2……）当依据，存成 said（原话与日期）；只有你说的、没有卡片时把握"中"，
// 有卡片也有你说的至少"中"。
import '../ai/person_network_assets.dart';
import 'portrait_input.dart';

const _code = r'(?<![A-Za-z0-9])(?:[cC](?:\d{2}|[01]\d{2})|[uU]\d{1,2})(?![A-Za-z0-9])', _more = '(?:\\s*(?:[、,，;；/和与及到至~-]|\\s)\\s*$_code)*';
final _bracketed = RegExp('\\s*[（(\\[【]\\s*(?:依据|参见|见|如|来自)?\\s*[:：]?\\s*$_code$_more\\s*(?:等)?\\s*[）)\\]】]');
final _bare = RegExp('\\s*$_code($_more)\\s*');

/// 去掉正文里的依据编号（c01、u2……）：那是给模型标依据用的，用户看不懂（2026-12-27 用户报的）。依据另存在 cards / said 里，界面上能点开看。
/// 括号里的整个去掉；写进句子的换成"那条记录""那几条记录"。
String withoutCodes(String text) => text.replaceAll(_bracketed, '').replaceAllMapped(_bare, (m) => m[1]!.isEmpty ? '那条记录' : '那几条记录').trim();

Set<String> _enum(String list, String field) =>
    {for (final v in (((personPortraitSchema['properties'] as Map)[list] as Map)['items'] as Map)['properties'][field]['enum'] as List) v as String};

final _layers = _enum('findings', 'layer'), _dimensions = _enum('findings', 'dimension'), _frameworks = _enum('findings', 'framework');

/// high / medium / low。[dates]：依据卡片的日期。
String portraitConfidence(List<String> dates, {String? dimension}) {
  final ds = dates.toSet().toList()..sort();
  final span = ds.isEmpty ? 0 : DateTime.parse(ds.last).difference(DateTime.parse(ds.first)).inDays;
  final level = dates.length >= 4 || (dates.length >= 3 && span >= 30) ? 'high' : dates.length >= 2 ? 'medium' : 'low';
  return dimension == 'emotional_stability' && level == 'high' ? 'medium' : level;
}

({Map<String, Object?>? portrait, List<String> structural, List<String> dropped}) checkPortrait(Object? raw, PortraitInput input) {
  if (raw is! Map) return (portrait: null, structural: const ['顶层应是一个 JSON 对象'], dropped: const []);
  final structural = <String>[];
  for (final k in const ['summary', 'network']) {
    if (raw[k] is! String) structural.add('缺少 $k 或不是字符串');
  }
  for (final k in const ['tags', 'findings', 'gaps', 'questions']) {
    if (raw[k] is! List) structural.add('缺少 $k 或不是数组');
  }
  if (structural.isNotEmpty) return (portrait: null, structural: structural, dropped: const []);
  if ((raw['summary'] as String).trim().isEmpty) structural.add('summary 为空');
  final dropped = <String>[];
  List<String> keysOf(Object? v, Map<String, Object?> valid) =>
      v is! List ? const [] : ({for (final c in v) if (c is String && valid.containsKey(c.trim())) c.trim()}.toList()..sort());
  // 依据：卡片编号和"你说的"编号；两样都没有 = 不合格（null）
  ({List<String> cards, List<String> said})? cardsOf(Object? v) {
    if (v is! List) return null;
    final cards = keysOf(v, input.cardIds), said = keysOf(v, input.said);
    return cards.isEmpty && said.isEmpty ? null : (cards: cards, said: said);
  }

  String level(({List<String> cards, List<String> said}) k, {String? dimension}) {
    final l = portraitConfidence([for (final c in k.cards) input.cardDates[c]!], dimension: dimension);
    return k.said.isNotEmpty && l == 'low' ? 'medium' : l;
  }

  List<Map<String, String>> saidOf(List<String> keys) => [for (final k in keys) {'text': input.said[k]!.text, 'date': input.said[k]!.date}];

  final findings = <Map<String, Object?>>[];
  for (final f in raw['findings'] as List) {
    final keys = f is Map ? cardsOf(f['cards']) : null, statement = f is Map ? f['statement'] : null;
    if (f is! Map || keys == null || statement is! String || statement.trim().isEmpty || !_layers.contains(f['layer']) ||
        !_dimensions.contains(f['dimension']) || !_frameworks.contains(f['framework'])) {
      dropped.add('分析不合格：${f is Map ? '${f['statement']}'.characters24 : f}');
      continue;
    }
    findings.add({
      'layer': f['layer'], 'dimension': f['dimension'], 'framework': f['framework'], 'statement': withoutCodes(statement),
      'cards': [for (final k in keys.cards) input.cardIds[k]],
      if (keys.said.isNotEmpty) 'said': saidOf(keys.said),
      'confidence': level(keys, dimension: f['dimension'] as String),
    });
  }
  final tags = <Map<String, Object?>>[], seen = <String>{};
  for (final t in raw['tags'] as List) {
    final keys = t is Map ? cardsOf(t['cards']) : null, text = t is Map && t['text'] is String ? withoutCodes(t['text'] as String) : '';
    if (t is! Map || keys == null || text.isEmpty || text.length > 10 || !_layers.contains(t['layer'])) {
      dropped.add('标签不合格：${t is Map ? t['text'] : t}');
      continue;
    }
    if (!seen.add(text)) continue;
    tags.add({'text': text, 'layer': t['layer'], 'cards': [for (final k in keys.cards) input.cardIds[k]],
      if (keys.said.isNotEmpty) 'said': saidOf(keys.said), 'confidence': level(keys)});
  }
  if (findings.isEmpty) structural.add('没有一条 finding 带上合法的依据编号（只能用输入里出现过的卡片编号或 u 编号）');
  if (structural.isNotEmpty) return (portrait: null, structural: structural, dropped: dropped);
  List<String> strings(Object? v) => [for (final x in v as List) if (x is String && x.trim().isNotEmpty) withoutCodes(x)];
  return (
    portrait: {
      'summary': withoutCodes(raw['summary'] as String),
      'tags': tags,
      'findings': findings,
      'network': withoutCodes(raw['network'] as String),
      'gaps': strings(raw['gaps']),
      'questions': strings(raw['questions']),
    },
    structural: const [],
    dropped: dropped,
  );
}

extension on String {
  String get characters24 => length > 24 ? substring(0, 24) : this;
}
