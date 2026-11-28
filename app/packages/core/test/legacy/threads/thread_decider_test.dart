import 'package:test/test.dart';
import 'package:zizhuan_core/infra/src/ai/clients.dart';
import 'package:zizhuan_core/infra/src/ai/envelope.dart';
import 'package:zizhuan_core/legacy/threads/src/ai/thread_decider.dart';
import 'package:zizhuan_core/infra/src/ai/decision.dart';

const _assignments = {
  '中介小刘说周三还有一套可以看。': ('housing', .89),
  '晚上回来跑了 5 公里。': ('fitness', .96),
  '数据整理了一遍，有点累。': ('research', .91),
  '和小张吃饭聊毕业去向。': ('none', .91),
  '倒车入库练了一下午，还是压线。': ('driving', .94),
  '一个人在家把参数又调了一轮，没什么起色。': ('research', .94),
};
const _classifications = {
  '下午和小张、老李在实验室调了一下午设备，终于弄好了。': ('progress', .79),
  '今天把对照组跑完了，准确率比上周高了 3 个点。': ('progress', .81),
  '和阿杰吃饭，顺便吐槽了一句实验室空调太冷。': ('unrelated', .30),
  '跟妈妈打电话，说最近课题挺忙的。': ('mention', .25),
  '课题组例会，陈老师说 RFFI 那个方向先放一放，等设备到了再说。': ('status_change', .25),
  '决定这个实验先停两周，先准备开题答辩。': ('status_change', .91),
  '早上去菜市场买了点菜。': ('unrelated', .56),
  '看了两套房，第一套采光太差。': ('unrelated', .87),
};

class ClefHttp extends ModelHttp {
  final bodies=<Map>[];
  int? failure;
  @override
  Future<HttpOutcome> postJson(Uri uri,String bearer,Object body,{Duration total=const Duration(seconds:30),Map<String,String> headers=const {}}) async {
    expect(uri.toString(),'https://host1.example.invalid/client/v4/accounts/account/ai/run/@cf/cloudflare/clef');
    expect(bearer,'token');
    final data=body as Map,state=data['state'] as Map,questions=data['questions'] as Map;
    bodies.add(data);
    expect(questions.length,lessThanOrEqualTo(20));
    if(failure!=null) return HttpOutcome(failure,{},Duration.zero);
    final answers=<String,Map>{};
    for(final entry in questions.entries){
      final q=entry.value as Map,options=(q['criteria'] as Map).keys.cast<String>().toList();
      expect(q['type'],'choice');expect(q['instructions'],contains('`'));
      expect(q['instructions'] as String,isNot(matches(RegExp(r'[\u4e00-\u9fff]'))));
      final index=int.parse((entry.key as String).substring(1));
      final choosing=(entry.key as String).startsWith('a'),status=(entry.key as String).startsWith('s');
      final text=((state[choosing?'events':'entries']) as List)[index] as String;
      final answer=status?('paused',.91):choosing?(_assignments[text]??('research',.9)):_classifications[text]!;
      answers[entry.key as String]={'choice':answer.$1,'confidence':answer.$2,
        'probabilities':{for(final option in options) option:option==answer.$1?answer.$2:(1-answer.$2)/(options.length-1)}};
    }
    return HttpOutcome(200,{'success':true,'errors':[],'result':{'answers':answers}},Duration.zero);
  }
}

void main(){
  const candidates=<ThreadCandidate>[(id:'research',title:'课题实验',aliases:[]),(id:'housing',title:'找房子',aliases:[]),
    (id:'fitness',title:'健身',aliases:[]),(id:'driving',title:'学车',aliases:[])];
  test('03 §2.1 T1/T2 固定响应：state 路径、英文指令、概率与四分类，状态只追加 paused/ended/unclear 题',() async{
    final http=ClefHttp();addTearDown(http.close);
    final decider=ClefThreadDecider(CloudflareAi(http,account:'account',token:'token'));
    var reserved=0;
    Future<void> before() async{reserved++;}
    final choices=await decider.choose([for(final e in _assignments.entries)(eventKey:e.key,text:e.key,candidates:candidates)],beforeRequest:before);
    for(final e in _assignments.entries){expect(choices[e.key],(threadId:e.value.$1=='none'?null:e.value.$1,probability:e.value.$2));}
    final kinds=await decider.classify([for(final e in _classifications.entries)(eventKey:e.key,threadId:'research',text:e.key,threadTitle:'课题实验')],beforeRequest:before);
    for(final e in _classifications.entries){
      final result=kinds[threadAnswerKey(e.key,'research')]!;
      expect(result.kind,e.value.$1);expect(result.confidence,e.value.$2);
      expect(result.targetStatus,e.value.$1=='status_change'?'paused':null);
    }
    expect(http.bodies,hasLength(3));expect(reserved,3);
    expect(((http.bodies.last['questions'] as Map).values.first as Map)['criteria'],{'paused':'explicitly paused or temporarily stopped','ended':'explicitly completed or permanently ended','unclear':'neither is explicit'});
  });
  test('clef 每批最多20题且每个实际请求预占一次，认证失败保留 ProviderErrorKind',() async{
    final http=ClefHttp();addTearDown(http.close);
    final decider=ClefThreadDecider(CloudflareAi(http,account:'account',token:'token'));
    var reserved=0;
    Future<void> before() async{reserved++;}
    final result=await decider.choose([for(var i=0;i<21;i++)(eventKey:'e$i',text:'未知',candidates:candidates)],beforeRequest:before);
    expect(result,hasLength(21));expect(http.bodies,hasLength(2));expect(reserved,2);
    http.failure=401;
    await expectLater(decider.choose([(eventKey:'x',text:'未知',candidates:candidates)],beforeRequest:before),
      throwsA(isA<DecisionError>().having((e)=>e.kind,'kind',ProviderErrorKind.auth)));
    expect(reserved,3);
  });
}
