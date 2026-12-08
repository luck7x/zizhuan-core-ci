// 卡片详情"AI 总结想法"：原文按小句编号；模型输出的校验（编号不对、顺序反了、空想法丢掉，最多 3 条，数组写成字符串照认）；
// 一次请求的往返；用总结的正文存为想法（来源 = 依据的小句，标"改过"，补充两项一起存）。
import 'package:drift/native.dart';
import 'package:test/test.dart';
import 'package:timezone/data/latest.dart' as tzdata;
import 'package:zizhuan_core/assembly/assembly.dart';
import 'package:zizhuan_core/base/src/clock.dart';
import 'package:zizhuan_core/infra/src/ai/clients.dart';
import 'package:zizhuan_core/infra/src/ai/model_config.dart';
import 'package:zizhuan_core/infra/src/commands/command_log.dart';
import 'package:zizhuan_core/thoughts/src/ai/card_thoughts_summary.dart';
import 'package:zizhuan_core/thoughts/src/commands/thoughts.dart';

class _Http extends ModelHttp {
  _Http(this.input);
  final Object input;
  Object? body;
  @override
  Future<HttpOutcome> postJson(Uri uri, String bearer, Object body,
      {Duration total = const Duration(seconds: 30), Map<String, String> headers = const {}}) async {
    this.body = body;
    return HttpOutcome(200, {'stop_reason': 'tool_use', 'content': [{'type': 'tool_use', 'input': input}]}, Duration.zero);
  }
}

const card = '今天组会又被问进度。其实问题不在写得慢，是我一直不敢交半成品。以后先交草稿再改。晚上吃了面。';

void main() {
  setUpAll(tzdata.initializeTimeZones);

  test('原文按小句编号；校验：编号不对、顺序反了、空想法丢掉，最多 3 条；数组写成字符串照认', () {
    final input = cardThoughtsInput(card);
    expect(input.message, startsWith('卡片原文（按小句编号）：\ns1 今天组会又被问进度。'));
    expect(input.clauses, hasLength(5));
    Map<String, String> item(String from, String to, String thought, {String trigger = '', String obstacle = ''}) =>
        {'from': from, 'to': to, 'thought': thought, 'trigger': trigger, 'obstacle': obstacle};
    final got = checkCardThoughts({'thoughts': [
      item('s2', 's4', '我拖的不是速度，是不敢交半成品；以后先交草稿再改。', trigger: '组会又被问进度', obstacle: ''),
      item('s9', 's9', '编号不存在'),
      item('s4', 's2', '顺序反了'),
      item('s1', 's1', '  '),
    ]}, input.clauses)!;
    expect(got, hasLength(1));
    expect(card.substring(got.single.start, got.single.end), '其实问题不在写得慢，是我一直不敢交半成品。以后先交草稿再改。');
    expect((got.single.trigger, got.single.obstacle), ('组会又被问进度', null));
    expect(checkCardThoughts({'thoughts': '[{"from":"s1","to":"s1","thought":"a","trigger":"","obstacle":""}]'}, input.clauses), hasLength(1));
    expect(checkCardThoughts({'thoughts': [for (var i = 0; i < 5; i++) item('s1', 's1', '第$i条')]}, input.clauses), hasLength(3));
    expect(checkCardThoughts({'nope': 1}, input.clauses), isNull);
  });

  test('一次请求：系统提示、强制工具、编号原文；返回解析成位置；没有小句不请求', () async {
    final http = _Http({'thoughts': [{'from': 's4', 'to': 's4', 'thought': '先交草稿再改。', 'trigger': '', 'obstacle': '不敢交半成品'}]});
    final r = await askCardThoughts(http, ModelConfig.defaults, key: 'k', model: 'm', text: card);
    final body = http.body as Map;
    expect(body['system'], cardThoughtsPrompt);
    expect(((body['messages'] as List).single as Map)['content'], cardThoughtsInput(card).message);
    expect(card.substring(r.items!.single.start, r.items!.single.end), '以后先交草稿再改。');
    expect(r.items!.single.obstacle, '不敢交半成品');
    final none = _Http({});
    expect((await askCardThoughts(none, ModelConfig.defaults, key: 'k', model: 'm', text: '   ')).items, isEmpty);
    expect(none.body, isNull);
  });

  test('用总结的正文存为想法：来源是依据的那段、标"改过"、补充两项存上；同一段再存被拒', () async {
    final db = assembledDb(NativeDatabase.memory());
    final s = assembledStore(db, FakeClock(DateTime.utc(2026, 12, 7, 4).millisecondsSinceEpoch));
    final id = await cardCommands(s).writeCard(card, autoAnalyze: false);
    final span = checkCardThoughts({'thoughts': [{'from': 's2', 'to': 's4', 'thought': 'x', 'trigger': '', 'obstacle': ''}]},
        cardThoughtsInput(card).clauses)!.single;
    final cmds = ThoughtCommands(s);
    await cmds.saveFromCard(id, cardRevision: 1, start: span.start, end: span.end, body: '我拖的不是速度，是不敢交半成品。', trigger: '组会被问进度');
    final row = (await s.q('SELECT source, body, origin_text, edited, trigger_text, obstacle_text FROM thoughts')).single;
    expect(row, {'source': 'card_manual', 'body': '我拖的不是速度，是不敢交半成品。', 'origin_text': '其实问题不在写得慢，是我一直不敢交半成品。以后先交草稿再改。',
      'edited': 1, 'trigger_text': '组会被问进度', 'obstacle_text': null});
    await expectLater(cmds.saveFromCard(id, cardRevision: 1, start: span.start, end: span.end, body: '再存一次'),
        throwsA(isA<CommandRejected>().having((e) => e.reason, 'reason', 'already_saved')));
    await db.close();
  });
}
