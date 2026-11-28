import 'dart:convert';

import 'package:characters/characters.dart';
import 'package:crypto/crypto.dart';

import 'keywords.dart';

class SuggestionMember {
  const SuggestionMember(
    this.eventKey,
    this.cardId,
    this.day,
    this.text,
    this.summary,
  );
  final String eventKey, cardId, day, text, summary;
  Set<String> get keywords => matterKeywords('$summary $text');
}

String suggestionSignature(Iterable<String> cards) => sha256
    .convert(utf8.encode((cards.toSet().toList()..sort()).join()))
    .toString();

bool sameSuggestion(Set<String> a, Set<String> b) {
  final smaller = a.length < b.length ? a.length : b.length;
  return smaller > 0 && a.intersection(b).length / smaller >= .5;
}

String suggestionTitle(List<SuggestionMember> members) {
  final texts = members
      .map(
        (m) =>
            (m.summary.trim().isEmpty ? m.text : m.summary).characters.toList(),
      )
      .toList();
  final first = texts.first;
  final lengths = List<int>.generate(first.length, (i) => i + 1);
  for (final text in texts.skip(1)) {
    var previous = List<int>.filled(text.length + 1, 0);
    final bestEnd = List<int>.filled(first.length, 0);
    for (var i = 0; i < first.length; i++) {
      final current = List<int>.filled(text.length + 1, 0);
      for (var j = 0; j < text.length; j++) {
        if (first[i] == text[j]) current[j + 1] = previous[j] + 1;
        if (current[j + 1] > bestEnd[i]) bestEnd[i] = current[j + 1];
      }
      previous = current;
    }
    for (var i = 0; i < lengths.length; i++) {
      if (bestEnd[i] < lengths[i]) lengths[i] = bestEnd[i];
    }
  }
  final punctuation = RegExp(r'^[\s\p{P}\p{S}]$', unicode: true);
  String best = '';
  for (var end = 0; end < first.length; end++) {
    var part = first.sublist(end + 1 - lengths[end], end + 1);
    while (part.isNotEmpty && punctuation.hasMatch(part.first)) {
      part = part.sublist(1);
    }
    while (part.isNotEmpty && punctuation.hasMatch(part.last)) {
      part = part.sublist(0, part.length - 1);
    }
    if (part.length >= 2 && part.length > best.characters.length) {
      best = part.join();
    }
  }
  if (best.isNotEmpty) return best;
  // 无公共子串时取与其它成员关键词平均相似度最高的一件，稳定地用 key 打破平局。
  final ranked = [...members]
    ..sort((a, b) {
      double affinity(SuggestionMember m) => members.fold<double>(
        0,
        (v, n) => v + keywordSimilarity(m.keywords, n.keywords),
      );
      final score = affinity(b).compareTo(affinity(a));
      return score != 0 ? score : a.eventKey.compareTo(b.eventKey);
    });
  return (ranked.first.summary.trim().isEmpty
          ? ranked.first.text
          : ranked.first.summary)
      .characters
      .take(12)
      .join();
}

// 最多 200 对 = 10 批，为整簇与冷却保留至少 10 次调用。
List<(int, int)> suggestionNeighbours(List<SuggestionMember> members) {
  final keys = members.map((m) => m.keywords).toList();
  final pairs = <(int, int)>{};
  for (var i = 0; i < members.length; i++) {
    final others =
        [
          for (var j = 0; j < members.length; j++)
            if (i != j && keywordSimilarity(keys[i], keys[j]) >= .10) j,
        ]..sort((a, b) {
          final score = keywordSimilarity(
            keys[i],
            keys[b],
          ).compareTo(keywordSimilarity(keys[i], keys[a]));
          return score != 0
              ? score
              : members[a].eventKey.compareTo(members[b].eventKey);
        });
    for (final j in others.take(5)) {
      pairs.add(i < j ? (i, j) : (j, i));
    }
  }
  final ranked = pairs.toList()
    ..sort((a, b) {
      final score = keywordSimilarity(
        keys[b.$1],
        keys[b.$2],
      ).compareTo(keywordSimilarity(keys[a.$1], keys[a.$2]));
      return score != 0
          ? score
          : a.$1 != b.$1
          ? a.$1.compareTo(b.$1)
          : a.$2.compareTo(b.$2);
    });
  return ranked.take(200).toList();
}

List<List<SuggestionMember>> suggestionComponents(
  List<SuggestionMember> members,
  List<(int, int)> edges,
) {
  final parent = List<int>.generate(members.length, (i) => i);
  int root(int i) {
    while (parent[i] != i) {
      i = parent[i];
    }
    return i;
  }

  for (final (a, b) in edges) {
    parent[root(a)] = root(b);
  }
  final groups = <int, List<SuggestionMember>>{};
  for (var i = 0; i < members.length; i++) {
    (groups[root(i)] ??= []).add(members[i]);
  }
  return groups.values
      .where(
        (g) =>
            g.map((m) => m.cardId).toSet().length >= 3 &&
            g.map((m) => m.day).toSet().length >= 2,
      )
      .toList();
}
