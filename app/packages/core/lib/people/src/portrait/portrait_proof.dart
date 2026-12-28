// 写完的画像逐句校对一遍（docs/autobiography-plan.md §7.3；人物画像和自画像共用）：把材料、整份画像（不带写的时候的草稿）和程序查出来的可疑处
// 交回同一个模型，只要它交出要改的句子（原句、为什么、改成什么；空 = 删掉），由程序换进去——没点到的句子一个字都不会动。
import 'dart:convert';

/// 写的时候的草稿，校对时不带。
const portraitDrafts = {'sorted', 'thinking'};

/// 不改的：草稿；别人说过的话（原话，另外一字不差地核对过，改了人称反而对不上）。
const _untouched = {...portraitDrafts, 'quote'};

String proofMessage(String material, Map<String, Object?> raw, List<String> hints) => [
      '材料：\n$material',
      '要校对的画像：\n${jsonEncode({for (final MapEntry(:key, :value) in raw.entries) if (!portraitDrafts.contains(key)) key: value})}',
      if (hints.isNotEmpty) '程序查出来的：\n${hints.map((h) => '- $h').join('\n')}',
    ].join('\n\n');

/// 把要改的句子换进去。抄得不准、在正文里找不到的那条不算（[missed]）。
({Map<String, Object?> raw, int applied, List<String> missed}) applyEdits(Map<String, Object?> raw, Object? reply) {
  final edits = [
    for (final e in (reply is Map && reply['edits'] is List ? reply['edits'] as List : const []))
      if (e is Map && e['old'] is String && e['new'] is String && (e['old'] as String).trim().isNotEmpty) (old: (e['old'] as String).trim(), now: (e['new'] as String).trim()),
  ];
  final hit = <String>{};
  String fix(String text) {
    for (final e in edits) {
      // 太短的（"他"）只在整段就是它的时候才换（几个词那一栏）
      if (text.trim() != e.old && (e.old.length < 4 || !text.contains(e.old))) continue;
      hit.add(e.old);
      text = text.replaceAll(e.old, e.now);
    }
    return text;
  }

  Object? walk(Object? v) => switch (v) {
        final String s => fix(s),
        final Map m => {for (final MapEntry(:key, :value) in m.entries) key as String: _untouched.contains(key) ? value : walk(value)},
        final List l => [for (final x in l) walk(x)],
        _ => v,
      };
  return (raw: (walk(raw) as Map).cast<String, Object?>(), applied: hit.length, missed: [for (final e in edits) if (!hit.contains(e.old)) e.old]);
}
