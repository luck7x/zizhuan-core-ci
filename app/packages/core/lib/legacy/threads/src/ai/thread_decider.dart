import '../../../../infra/src/ai/clients.dart';
import '../../../../infra/src/ai/envelope.dart';
import '../../../../infra/src/ai/decision.dart';

typedef ThreadCandidate = ({String id, String title, List<String> aliases});
typedef ThreadChoiceQuestion = ({String eventKey, String text, List<ThreadCandidate> candidates});
typedef ThreadKindQuestion = ({String eventKey, String threadId, String text, String threadTitle});
typedef ThreadChoice = ({String? threadId, double probability});
typedef ThreadClassification = ({String kind, double probability, double confidence, String? targetStatus, double? statusProbability});

String threadAnswerKey(String eventKey, String threadId) => '$eventKey:$threadId';

abstract interface class ThreadDecider {
  /// 每次实际服务请求前调用 beforeRequest，由任务统一校验租约、上下文及额度。
  Future<Map<String, ThreadChoice>> choose(List<ThreadChoiceQuestion> questions, {required BeforeDecisionRequest beforeRequest});
  Future<Map<String, ThreadClassification>> classify(List<ThreadKindQuestion> questions, {required BeforeDecisionRequest beforeRequest});
}

/// 03 §2.1：英文指令，用户文字只放 state，反引号引用；每批最多 20 题。
class ClefThreadDecider implements ThreadDecider {
  ClefThreadDecider(this.ai);
  final CloudflareAi ai;
  bool get hasCredentials => ai.account.trim().isNotEmpty && ai.token.trim().isNotEmpty;

  Future<Map<String, Map>> _ask(Map state, Map<String, Map> questions, BeforeDecisionRequest before) async {
    await before();
    final (answers, problem, _) = await ai.ask(state, questions);
    if (problem != null) {
      final kind = problem.startsWith('envelope: ')
          ? ProviderErrorKind.values.where((k) => problem == 'envelope: ${k.name}').firstOrNull : null;
      throw DecisionError(kind ?? ProviderErrorKind.badResponse);
    }
    return answers!;
  }

  double _probability(Map answer) {
    final value = (answer['probabilities'] as Map?)?[answer['choice']];
    if (value is! num || !value.isFinite || value < 0 || value > 1) throw const DecisionError(ProviderErrorKind.badResponse);
    return value.toDouble();
  }

  @override
  Future<Map<String, ThreadChoice>> choose(List<ThreadChoiceQuestion> questions, {required BeforeDecisionRequest beforeRequest}) async {
    final result = <String, ThreadChoice>{};
    for (var offset = 0; offset < questions.length; offset += 20) {
      final batch = questions.skip(offset).take(20).toList();
      final state = {'events': [for (final q in batch) q.text], 'threads': [for (final q in batch)
        {for (final t in q.candidates) t.id: {'title': t.title, 'aliases': t.aliases}}]};
      final requests = <String, Map>{for (var i = 0; i < batch.length; i++) 'a$i': {
        'type': 'choice', 'instructions': 'Which long-running matter in `threads[$i]` does `events[$i]` belong to? Choose none if none fits.',
        'criteria': {for (final t in batch[i].candidates) t.id: 'the matter described by `threads[$i].${t.id}`', 'none': 'none of the listed matters'},
      }};
      final answers = await _ask(state, requests, beforeRequest);
      for (var i = 0; i < batch.length; i++) {
        final a = answers['a$i']!;
        result[batch[i].eventKey] = (threadId: a['choice'] == 'none' ? null : a['choice'] as String, probability: _probability(a));
      }
    }
    return result;
  }

  @override
  Future<Map<String, ThreadClassification>> classify(List<ThreadKindQuestion> questions, {required BeforeDecisionRequest beforeRequest}) async {
    final result = <String, ThreadClassification>{};
    for (var offset = 0; offset < questions.length; offset += 20) {
      final batch = questions.skip(offset).take(20).toList();
      final state = {'entries': [for (final q in batch) q.text], 'threads': [for (final q in batch) q.threadTitle]};
      final requests = <String, Map>{for (var i = 0; i < batch.length; i++) 'k$i': {
        'type': 'choice', 'instructions': "Relative to the user's long-running matter `threads[$i]`, what is `entries[$i]`?",
        'criteria': {'progress': 'concrete work or measurable progress', 'mention': 'mentioned in passing, no work done',
          'status_change': 'explicitly pauses or ends the matter', 'unrelated': 'not about this matter'},
      }};
      final answers = await _ask(state, requests, beforeRequest);
      final statusQuestions = <String, Map>{};
      for (var i = 0; i < batch.length; i++) {
        final a = answers['k$i']!, confidence = a['confidence'];
        if (confidence is! num || !confidence.isFinite || confidence < 0 || confidence > 1) {
          throw const DecisionError(ProviderErrorKind.badResponse);
        }
        result[threadAnswerKey(batch[i].eventKey, batch[i].threadId)] = (kind: a['choice'] as String,
          probability: _probability(a), confidence: confidence.toDouble(), targetStatus: null, statusProbability: null);
        if (a['choice'] == 'status_change') {
          statusQuestions['s$i'] = {
            'type': 'choice', 'instructions': 'What status is explicitly stated for `threads[$i]` in `entries[$i]`? Never infer restarting.',
            'criteria': {'paused': 'explicitly paused or temporarily stopped', 'ended': 'explicitly completed or permanently ended', 'unclear': 'neither is explicit'},
          };
        }
      }
      if (statusQuestions.isNotEmpty) {
        final statuses = await _ask(state, statusQuestions, beforeRequest);
        for (var i = 0; i < batch.length; i++) {
          final a = statuses['s$i'];
          if (a == null) continue;
          final key = threadAnswerKey(batch[i].eventKey, batch[i].threadId), old = result[key]!;
          result[key] = (kind: old.kind, probability: old.probability, confidence: old.confidence,
            targetStatus: a['choice'] == 'unclear' ? null : a['choice'] as String, statusProbability: _probability(a));
        }
      }
    }
    return result;
  }
}
