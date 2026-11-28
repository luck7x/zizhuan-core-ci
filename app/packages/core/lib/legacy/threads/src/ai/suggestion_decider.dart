import '../../../../infra/src/ai/clients.dart';
import '../../../../infra/src/ai/envelope.dart';
import '../../../../infra/src/ai/decision.dart';

typedef SuggestionPair = ({String a,String b});

abstract interface class SuggestionDecider {
  Future<List<double>> pairs(List<SuggestionPair> pairs,{required BeforeDecisionRequest beforeRequest});
  Future<List<double>> coherent(List<List<String>> groups,{required BeforeDecisionRequest beforeRequest});
}

class ClefSuggestionDecider implements SuggestionDecider {
  ClefSuggestionDecider(this.ai);
  final CloudflareAi ai;
  bool get hasCredentials=>ai.account.trim().isNotEmpty && ai.token.trim().isNotEmpty;

  Future<List<double>> _ask(List<Object> entries,bool pairs,BeforeDecisionRequest beforeRequest) async {
    final result=<double>[];
    for(var offset=0;offset<entries.length;offset+=20) {
      final batch=entries.skip(offset).take(20).toList();
      final questions={for(var i=0;i<batch.length;i++)'s$i':{
        'type':'noul','instructions':pairs
          ? 'Do `entries[$i].a` and `entries[$i].b` concern the same long-running personal matter the user is working on, rather than merely similar topics?'
          : 'Do all records in `entries[$i]` concern one and the same long-running personal matter the user is working on?',
        'criteria':{'true':'one and the same long-running personal matter','false':'different matters or merely similar topics'}}};
      await beforeRequest();
      final (body,error,_)=await ai.run('@cf/cloudflare/clef',{'state':{'entries':batch},'questions':questions});
      if(error!=null)throw DecisionError(error);
      final answers=body?['answers'];
      if(answers is! Map)throw const DecisionError(ProviderErrorKind.badResponse);
      for(var i=0;i<batch.length;i++) {
        final answer=answers['s$i'],probability=answer is Map?answer['noul']:null;
        if(probability is! num || !probability.isFinite || probability<0 || probability>1)throw const DecisionError(ProviderErrorKind.badResponse);
        result.add(probability.toDouble());
      }
    }
    return result;
  }
  @override
  Future<List<double>> pairs(List<SuggestionPair> pairs,{required BeforeDecisionRequest beforeRequest})=>
    _ask([for(final p in pairs){'a':p.a,'b':p.b}],true,beforeRequest);
  @override
  Future<List<double>> coherent(List<List<String>> groups,{required BeforeDecisionRequest beforeRequest})=>_ask(groups,false,beforeRequest);
}
