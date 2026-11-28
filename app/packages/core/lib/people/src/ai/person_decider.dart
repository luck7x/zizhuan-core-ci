import '../../../infra/src/ai/clients.dart';
import '../../../infra/src/ai/envelope.dart';
import '../../../infra/src/ai/decision.dart';

const personResolutionThreshold = .85;
const personResolutionVersion = 'clef-people-v1';

typedef PersonCandidate = ({
  String id,
  String name,
  List<String> aliases,
  String evidence,
});
typedef PersonQuestion = ({
  String pendingKey,
  String surface,
  String descriptor,
  List<String> sentences,
  List<PersonCandidate> candidates,
});
typedef PersonDecision = ({String choice, double p, double? confidence});

abstract interface class PersonDecider {
  Future<Map<String, PersonDecision>> choose(
    List<PersonQuestion> questions, {
    required BeforeDecisionRequest beforeRequest,
  });
}

class ClefPersonDecider implements PersonDecider {
  ClefPersonDecider(this.ai);
  final CloudflareAi ai;
  bool get hasCredentials =>
      ai.account.trim().isNotEmpty && ai.token.trim().isNotEmpty;
  @override
  Future<Map<String, PersonDecision>> choose(
    List<PersonQuestion> questions, {
    required BeforeDecisionRequest beforeRequest,
  }) async {
    final result = <String, PersonDecision>{};
    for (var offset = 0; offset < questions.length; offset += 20) {
      final batch = questions.skip(offset).take(20).toList();
      final state = {
        'entries': [
          for (final q in batch)
            {
              'surface': q.surface,
              'descriptor': q.descriptor,
              'sentences': q.sentences,
              'people': {
                for (var j = 0; j < q.candidates.length; j++)
                  String.fromCharCode(66 + j): {
                    'name': q.candidates[j].name,
                    'aliases': q.candidates[j].aliases,
                    'context': q.candidates[j].evidence,
                  },
              },
            },
        ],
      };
      final prompts = {
        for (var i = 0; i < batch.length; i++)
          'p$i': {
            'type': 'choice',
            'instructions':
                'Who does `entries[$i].surface` refer to in `entries[$i].sentences`? '
                'Compare full names and aliases in `entries[$i].people`. A shared surname alone is never evidence of identity. '
                'A doctor giving the user instructions is a specific person even when unnamed: choose A, not G. '
                'G is only a class of people in general. H is not a person. Use I when uncertain; never infer a binding.',
            'criteria': {
              'A': 'a specific new person, including a specific unnamed person',
              for (var j = 0; j < batch[i].candidates.length; j++)
                String.fromCharCode(
                  66 + j,
                ): 'the known person in `entries[$i].people.${String.fromCharCode(66 + j)}`',
              'G': 'a class of people in general; no individual to remember',
              'H': 'not a person',
              'I': 'other or uncertain',
            },
          },
      };
      await beforeRequest();
      final (answers, problem, _) = await ai.ask(state, prompts);
      if (problem != null) {
        final error = problem.startsWith('envelope: ')
            ? ProviderErrorKind.values
                  .where((e) => e.name == problem.substring(10))
                  .firstOrNull
            : null;
        throw DecisionError(error ?? ProviderErrorKind.badResponse);
      }
      for (var i = 0; i < batch.length; i++) {
        final answer = answers!['p$i']!, choice = answer['choice'];
        final probability = answer['probabilities'] is Map
            ? (answer['probabilities'] as Map)[choice]
            : answer['confidence'];
        final confidence = answer['confidence'];
        if (choice is! String ||
            probability is! num ||
            !probability.isFinite ||
            probability < 0 ||
            probability > 1 ||
            (confidence != null &&
                (confidence is! num ||
                    !confidence.isFinite ||
                    confidence < 0 ||
                    confidence > 1))) {
          throw const DecisionError(ProviderErrorKind.badResponse);
        }
        result[batch[i].pendingKey] = (
          choice: choice,
          p: probability.toDouble(),
          confidence: (confidence as num?)?.toDouble(),
        );
      }
    }
    return result;
  }
}
