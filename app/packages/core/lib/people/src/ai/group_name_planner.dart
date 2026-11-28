import 'package:characters/characters.dart';

import '../pipeline/group_suggestions.dart';
import '../../../infra/src/db/store.dart';
import '../../../infra/src/ai/clients.dart';
import '../../../infra/src/jobs/request_quota.dart';

List<String> groupNameCandidates(
  List<String> summaries,
  List<String> threadTitles,
) {
  final candidates = <String>{};
  for (final value in [...threadTitles, ...summaries]) {
    final first = value
        .split(RegExp(r'[，,、；;：:。！？!?\n]'))
        .first
        .replaceAll(
          RegExp(r'^[\s\p{P}\p{S}]+|[\s\p{P}\p{S}]+$', unicode: true),
          '',
        )
        .characters
        .take(6)
        .join();
    if (first.characters.length >= 2) candidates.add(first);
    if (candidates.length == 5) break;
  }
  return candidates.toList();
}

/// clef 只在最多五个原文候选中选择，不生成自由文本；失败/无凭据返回 null，由入口使用默认名。
class ClefGroupNamePlanner implements GroupNamePlanner {
  ClefGroupNamePlanner(this.s, this.ai);
  final Store s;
  final CloudflareAi ai;
  @override
  Future<String?> name(
    List<String> summaries,
    List<String> threadTitles,
  ) async {
    if (ai.account.trim().isEmpty || ai.token.trim().isEmpty) return null;
    final candidates = groupNameCandidates(summaries, threadTitles);
    if (candidates.isEmpty || !await s.tx(() => reserveClefRequest(s))) {
      return null;
    }
    final state = {
      'summaries': summaries,
      'threads': threadTitles,
      'names': {
        for (var i = 0; i < candidates.length; i++) 'n$i': candidates[i],
      },
    };
    final questions = <String, Map>{
      'name': {
        'type': 'choice',
        'instructions': 'Select the best short group name from `names` for these people based only on their shared events in `summaries` and shared matters in `threads`. Choose none if no candidate fits.',
        'criteria': {
          for (var i = 0; i < candidates.length; i++)
            'n$i': 'the candidate name in `names.n$i`',
          'none': 'none of these candidate names fits',
        },
      },
    };
    try {
      final (answers, problem, _) = await ai.ask(state, questions);
      if (problem != null) return null;
      final choice = answers?['name']?['choice'];
      if (choice is! String || choice == 'none') return null;
      final index = int.tryParse(choice.substring(1));
      return index != null && index >= 0 && index < candidates.length
          ? candidates[index]
          : null;
    } catch (_) {
      return null;
    }
  }
}
