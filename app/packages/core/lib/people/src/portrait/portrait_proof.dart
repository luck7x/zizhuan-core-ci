// 写完的画像逐句校对一遍（docs/autobiography-plan.md §7.3；人物画像和自画像共用）：把材料、整份画像（不带写的时候的草稿）和程序查出来的可疑处
// 交回同一个模型，只要它交出要改的句子（原句、为什么、改成什么；空 = 删掉），由程序换进去——没点到的句子一个字都不会动。
import 'dart:convert';

import 'portrait_check.dart' show TidyText;

/// 写的时候的草稿，校对时不带。
const portraitDrafts = {'thinking'};

/// 不改的：草稿；别人说过的话（原话，另外一字不差地核对过，改了人称反而对不上）。
const _untouched = {...portraitDrafts, 'quote'};

String proofMessage(String material, Map<String, Object?> raw, List<String> hints) => [
      '材料：\n$material',
      '要校对的画像：\n${jsonEncode({for (final MapEntry(:key, :value) in raw.entries) if (!portraitDrafts.contains(key)) key: value})}',
      if (hints.isNotEmpty) '程序查出来的：\n${hints.map((h) => '- $h').join('\n')}',
    ].join('\n\n');

/// 把要改的句子换进去。抄得不准、在正文里找不到的那条不算（[missed]）。
/// [material]：最重的事里，材料撑得住的句子只许改、不许删——删掉第一句，剩下"这些事你一直没放下"，看不出是什么事（2026-12-29 真实画像）。
({Map<String, Object?> raw, int applied, List<String> missed}) applyEdits(Map<String, Object?> raw, Object? reply, {String material = ''}) {
  final lines = [for (final l in material.split('\n上一版').first.split('\n')) if (_grams(l) case final g when g.length >= 8) g];
  bool backed(String t) {
    final g = _grams(t);
    return g.length >= 6 && lines.any((l) => g.intersection(l).length >= g.length * .5);
  }

  final edits = [
    for (final e in (reply is Map && reply['edits'] is List ? reply['edits'] as List : const []))
      if (e is Map && e['old'] is String && e['new'] is String && (e['old'] as String).trim().isNotEmpty) (old: (e['old'] as String).trim(), now: (e['new'] as String).trim()),
  ];
  final hit = <String>{};
  // 位置都按原文找、一次换完：两条有重叠时只用范围大的那条，换进去的新句子不会再被别的改动碰到
  String fix(String text, {bool keep = false}) {
    final at = <({int from, int to, String now})>[];
    for (final e in [...edits]..sort((a, b) => b.old.length.compareTo(a.old.length))) {
      // 太短的（"他"）只在整段就是它的时候才换（几个词那一栏）
      if (text.trim() != e.old && e.old.length < 4) continue;
      if (keep && e.now.isEmpty && text.contains(e.old) && backed(e.old)) {
        hit.add(e.old);
        continue;
      }
      for (var i = text.indexOf(e.old); i >= 0; i = text.indexOf(e.old, i + e.old.length)) {
        hit.add(e.old);
        final end = i + e.old.length;
        if (at.every((x) => end <= x.from || i >= x.to)) at.add((from: i, to: end, now: e.now));
      }
    }
    if (at.isEmpty) return text;
    at.sort((a, b) => a.from.compareTo(b.from));
    final out = StringBuffer();
    var last = 0;
    for (final x in at) {
      out.write(text.substring(last, x.from));
      out.write(x.now);
      last = x.to;
    }
    return (out..write(text.substring(last))).toString().tidy();
  }

  Object? walk(Object? v, {bool heavy = false, String at = ''}) => switch (v) {
        final String s => fix(s, keep: heavy && at == 'text'),
        final Map m => {for (final MapEntry(:key, :value) in m.entries) key as String: _untouched.contains(key) ? value : walk(value, heavy: heavy || key == 'heavy', at: key)},
        final List l => [for (final x in l) walk(x, heavy: heavy, at: at)],
        _ => v,
      };
  return (raw: (walk(raw) as Map).cast<String, Object?>(), applied: hit.length, missed: [for (final e in edits) if (!hit.contains(e.old)) e.old]);
}

/// 正文里不该出现的说法（对着用户说"材料""用户"）：告诉校对的去改。"用户"可能是真话（TA 做用户运营），所以不直接删。
List<String> oddWords(Map<String, Object?> raw) {
  final out = <String>{};
  void walk(Object? v) {
    if (v is Map) {
      for (final MapEntry(:key, :value) in v.entries) {
        if (!_untouched.contains(key)) walk(value);
      }
    } else if (v is List) {
      v.forEach(walk);
    } else if (v is String) {
      for (final m in RegExp(r'[^。！？\n]*(材料|用户|卡片里|日记里|记录里|账上|账里|条目)[^。！？\n]*').allMatches(v)) {
        out.add('正文里有"${m[1]}"这样的说法：${m[0]!.trim()}');
      }
    }
  }

  walk(raw);
  return out.take(8).toList();
}

final _marks = RegExp(r'[\s，。、；：！？“”"「」…—（）()|｜\-]'), _sentences = RegExp(r'[^。！？!?\n]+');
Set<String> _grams(String t) {
  final x = t.replaceAll(_marks, '');
  return {for (var i = 0; i + 1 < x.length; i++) x.substring(i, i + 2)};
}

/// 用字几乎在材料里找不到的句子（两个字两个字地比，重合不到两成）：多半是写顺了手自己发挥的，交给校对的逐句核对。
/// 猜的、还没看清的、几个词本来就不是照抄，不查；[material] 里的上一版画像不算材料。
List<String> thinSentences(Map<String, Object?> raw, String material) {
  final known = _grams(material.split('\n上一版').first), out = <String>[];
  void walk(Object? v, String key) {
    if (v is Map) {
      for (final MapEntry(:key, :value) in v.entries) {
        if (!_untouched.contains(key) && !const {'words', 'title', 'guess', 'unseen', 'unsure', 'changed', 'his_side'}.contains(key)) walk(value, key as String);
      }
    } else if (v is List) {
      for (final x in v) {
        walk(x, key);
      }
    } else if (v is String) {
      for (final m in _sentences.allMatches(v)) {
        final g = _grams(m[0]!);
        if (g.length >= 8 && g.intersection(known).length < g.length * .2) out.add('「${m[0]!.trim()}」这句在材料里几乎找不到影子：没有依据就删掉');
      }
    }
  }

  walk(raw, '');
  return out.take(12).toList();
}
