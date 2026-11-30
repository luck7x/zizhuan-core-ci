// 全天整理的模型调用、校验、钟点换算（docs/m3-day-summary-plan §4）。场景全是虚构的。
import 'dart:convert';
import 'dart:io';

import 'package:test/test.dart';
import 'package:timezone/data/latest.dart' as tzdata;
import 'package:zizhuan_core/infra/src/ai/clients.dart';
import 'package:zizhuan_core/day/src/ai/day_summarizer.dart';
import 'package:zizhuan_core/day/src/ai/day_summary_v1_assets.dart';
import 'package:zizhuan_core/day/src/ai/day_summary_v2_assets.dart';
import 'package:zizhuan_core/infra/src/ai/envelope.dart';
import 'package:zizhuan_core/infra/src/ai/model_config.dart';
import 'package:zizhuan_core/legacy/extraction/src/ai/model_extractor.dart';
import 'package:zizhuan_core/base/src/clauses.dart';
import 'package:zizhuan_core/base/src/time_rules.dart' show dayClockMinutes;
import 'package:zizhuan_core/day/src/day_summary_check.dart';
import 'package:zizhuan_core/day/src/day_summary_context.dart';

import '../infra/model_formats_test.dart' show FakeModelHttp;

const _trap = '晚上 6 点和阿杰去吃火锅，吃到 7.40 左右。然后想去喝喜茶，可喜茶 8 点关门，赶过去时已经 8.10，'
    '只好去便利店买了饮料，在路边聊到 9 点多。阿杰说他月底要搬去杭州，我说到时候帮他搬。回来洗了个澡就躺下了。';

/// 一张卡（上海 11/12 22:40 写）的快照。
DayInput _input(String text, {List<DayFix> fixes = const []}) {
  final input = DateTime.parse('2026-11-12T22:40:00+08:00').millisecondsSinceEpoch;
  return DayInput('2026-11-12', 'h', [
    DayCard(key: 'c1', id: 'card1', revision: 1, text: text, tz: 'Asia/Shanghai', boundaryMin: 240, inputUtcMs: input),
  ], [
    for (final (i, (a, b)) in splitClauses(text).indexed) DayClause('c1.${i + 1}', 'c1', a, b, text.substring(a, b)),
  ], const [
    DayPerson('P1', '阿杰', null, [{'card': 'card1', 'pending': 'k1', 'surface': '阿杰'}]),
  ], fixes: fixes);
}

Map _scene(String title, List<String> src, {String slot = '晚上', String basis = 'stated', String start = '', String end = ''}) => {
      'title': title, 'slot': slot, 'slot_basis': basis, 'time_text': start, 'time_end_text': end, 'sources': src,
      'people': [{'person': 'P1', 'role': 'with'}],
    };

Map _out(List<Map> timeline, {List<Map> plans = const []}) => {
      'overview': {'text': '和阿杰吃火锅、路边聊天', 'sources': ['c1.1']},
      'timeline': timeline, 'backstory': [], 'plans': plans, 'reflections': [],
    };

void main() {
  setUpAll(tzdata.initializeTimeZones);

  test('随包的提示词与 schema 和 lab/model-contract 逐字一致（改了来源要重新运行 tools/gen_day_summary_assets.py）', () {
    expect(daySummaryV1Prompt, File('../../../lab/model-contract/day_summary_v1.prompt.md').readAsStringSync());
    expect(daySummaryV1Schema, jsonDecode(File('../../../lab/model-contract/day_summary_v1.schema.json').readAsStringSync()));
    expect(daySummaryV1Prompt, contains('做到几点为止'));
    expect(daySummaryV2Prompt, File('../../../lab/model-contract/day_summary_v2.prompt.md').readAsStringSync());
    expect(daySummaryV2Schema, jsonDecode(File('../../../lab/model-contract/day_summary_v2.schema.json').readAsStringSync()));
  });

  test('钟点换算：复用时间规则；深夜/凌晨算次日；裸钟点按记录时刻取上下午；"多/差不多/快"是大约', () {
    int? m(String w, [String? slot, int card = 1360]) => dayClockMinutes(w, slot: slot, cardMin: card)?.min;
    bool? ap(String w, [String? slot]) => dayClockMinutes(w, slot: slot, cardMin: 1360)?.approx;
    expect(m('晚上 8.10'), 20 * 60 + 10);
    expect(m('8.10', '晚上'), 20 * 60 + 10);
    expect(m('深夜1:10'), 25 * 60 + 10);
    expect(m('凌晨一点'), 25 * 60);
    expect(m('晚上十二点'), 24 * 60);
    expect(m('大早上 8.30'), 8 * 60 + 30);
    expect(m('8.30', '无', 600), 8 * 60 + 30);
    expect(m('8.30', '无', 1380), 20 * 60 + 30);
    expect([m('9 点多', '晚上'), ap('9 点多', '晚上')], [21 * 60, true]);
    expect([m('5.30 左右', '下午'), ap('5.30 左右', '下午')], [17 * 60 + 30, true]);
    expect([m('8 点差不多', '晚上'), m('快 11 点', '晚上')], [20 * 60, 23 * 60]);
    expect([m('昨天下午三点'), m('下午十点'), m('下午'), m('那会儿')], [null, null, null, null]);
  });

  test('校验：出处、名单、时间词必须在本条出处的连续原文里', () {
    final input = _input(_trap);
    expect(checkDaySummary(_out([_scene('吃火锅', ['c1.1', 'c1.2'], start: '晚上 6 点', end: '7.40 左右')]), input).ok, isTrue);
    final bad = checkDaySummary(_out([
      _scene('没出处', []),
      _scene('编号不存在', ['c1.99']),
      {..._scene('名单外', ['c1.1']), 'people': [{'person': 'P9', 'role': 'with'}]},
      _scene('借别处的时间', ['c1.3'], start: '晚上 6 点'),
      _scene('拼不相邻的', ['c1.1', 'c1.3'], start: '晚上 6 点和阿杰去吃火锅，然后'),
    ]), input);
    expect(bad.hard, hasLength(3));
    expect(bad.time, hasLength(2));
    final schema = checkDaySummary({'overview': 1}, input);
    expect(schema.hard, isNotEmpty);
    final noSource = checkDaySummary({..._out([]), 'overview': {'text': '一句话', 'sources': []}}, input);
    expect(noSource.hard.single, contains('没有出处'));
  });

  test('成形：开始/结束分开换算，只有结束时间的只有 end；"8 点就关门"不当到达时间；找不到的时间词去掉并改时段依据', () {
    final input = _input(_trap);
    final items = buildDayItems(_out([
      _scene('和阿杰吃火锅', ['c1.1', 'c1.2'], start: '晚上 6 点', end: '7.40 左右'),
      _scene('去喜茶发现关门', ['c1.3', 'c1.4', 'c1.5'], start: '8.10'),
      _scene('便利店买饮料路边聊天', ['c1.6', 'c1.7'], end: '9 点多'),
      _scene('回来洗澡躺下', ['c1.10'], slot: '晚上', basis: 'card_time'),
      _scene('编出来的时间', ['c1.8'], slot: '下午', start: '下午三点'),
    ], plans: [{'title': '帮阿杰搬家', 'time_text': '到时候', 'sources': ['c1.9']}]), input, model: 'm');
    final t = [for (final x in items['timeline'] as List) (x as Map)['time']];
    expect(t[0], {'start_text': '晚上 6 点', 'start': 18 * 60, 'end_text': '7.40 左右', 'end': 19 * 60 + 40, 'approx': true});
    expect(t[1], {'start_text': '8.10', 'start': 20 * 60 + 10});
    expect(t[2], {'end_text': '9 点多', 'end': 21 * 60, 'approx': true});
    expect(t[3], {'card_time': 22 * 60 + 40});
    expect(t[4], isEmpty);
    expect([(items['timeline'] as List)[4]['slot'], (items['timeline'] as List)[4]['slot_basis']], ['无', 'none']);
    expect(items['warnings'], [contains('下午三点')]);
    expect(items['plans'], [{'title': '帮阿杰搬家', 'sources': ['c1.9'], 'time_text': '到时候'}]);
    expect((items['clauses'] as Map)['c1.1'], ['c1', 0, _trap.indexOf('，') + 1]);
    expect(items['people'], {'P1': {'name': '阿杰', 'refs': [{'card': 'card1', 'pending': 'k1', 'surface': '阿杰'}]}});
  });

  test('成形：原文里的"2.50 元"不当钟点；人工改过的时间优先，多条重叠只说"见卡片"', () {
    const text = '晚上买了 2.50 元的水，在操场散步。';
    final a = buildDayItems(_out([_scene('买水', ['c1.1'], start: '2.50')]), _input(text), model: 'm');
    expect((a['timeline'] as List).single['time'], {'start_text': '2.50'});
    final one = _input(_trap, fixes: [const DayFix('c1', 0, 10, 18 * 60 + 30, 20 * 60)]);
    final b = buildDayItems(_out([_scene('和阿杰吃火锅', ['c1.1'], start: '晚上 6 点')]), one, model: 'm');
    expect((b['timeline'] as List).single['time'], {'start': 18 * 60 + 30, 'end': 20 * 60, 'fixed': true});
    final two = _input(_trap, fixes: [const DayFix('c1', 0, 5, 1, 2), const DayFix('c1', 5, 10, 3, 4)]);
    final c = buildDayItems(_out([_scene('和阿杰吃火锅', ['c1.1'])]), two, model: 'm');
    expect((c['timeline'] as List).single['time'], {'see_card': true});
  });

  group('请求', () {
    late FakeModelHttp http;
    setUp(() => http = FakeModelHttp());
    tearDown(() => http.close());
    HttpOutcome ok(Object o) => HttpOutcome(200, {'choices': [{'message': {'content': jsonEncode(o)}, 'finish_reason': 'stop'}]}, Duration.zero);
    const cfg = ModelConfig(baseUrl: 'https://provider.example/v1', format: ApiFormat.chat, model: 'card-model');
    ModelDaySummarizer summarizer() => ModelDaySummarizer(http, cfg, key: 'secret', model: defaultDaySummaryModel);

    test('不发 reasoning_effort、max_tokens 16384；返修带上次输出与错误，通过后成形', () async {
      final input = _input(_trap);
      http.script
        ..add(ok(_out([_scene('吃火锅', ['c1.1'], start: '7 点')])))
        ..add(ok(_out([_scene('吃火锅', ['c1.1'], start: '晚上 6 点')])));
      var before = 0;
      final r = await summarizer().summarize(input, beforeRequest: () async => before++);
      expect([r.error, r.model, before], [null, defaultDaySummaryModel, 2]);
      expect(((r.items!['timeline'] as List).single as Map)['time'], {'start_text': '晚上 6 点', 'start': 18 * 60});
      final first = http.calls.first.body as Map, second = http.calls.last.body as Map;
      expect([first['model'], first['max_tokens'], first.containsKey('reasoning_effort')], [defaultDaySummaryModel, 16384, false]);
      expect((first['messages'] as List).first, {'role': 'system', 'content': daySummaryV1Prompt});
      final repair = (second['messages'] as List).skip(2).toList();
      expect((repair[0] as Map)['role'], 'assistant');
      expect((repair[1] as Map)['content'], contains('"7 点"不在这一条自己出处的连续原文里'));
    });

    test('返修后时间词仍不对：去掉时间接受；结构仍不对：schemaViolation；服务错误只请求一次', () async {
      final input = _input(_trap);
      http.script.addAll([for (var i = 0; i < 2; i++) ok(_out([_scene('吃火锅', ['c1.1'], start: '7 点')]))]);
      final r = await summarizer().summarize(input, beforeRequest: () async {});
      expect(((r.items!['timeline'] as List).single as Map)['time'], isEmpty);
      http.script.addAll([for (var i = 0; i < 2; i++) ok(_out([_scene('吃火锅', ['c1.99'])]))]);
      expect((await summarizer().summarize(input, beforeRequest: () async {})).error, ProviderErrorKind.schemaViolation);
      http.calls.clear();
      http.script.add(HttpOutcome(200, {'error': {'message': 'standard text sync exhausted all local candidates'}}, Duration.zero));
      expect((await summarizer().summarize(input, beforeRequest: () async {})).error, ProviderErrorKind.unavailable);
      expect(http.calls, hasLength(1));
    });

    test('v2：发 v2 提示词；others 合格就带上，不合格不返修、整组不带并记 warning；基础层不合格照常返修', () async {
      final input = _input(_trap);
      Map other(List<String> src) => {'title': '搬去杭州', 'sources': src, 'people': [{'person': 'P1', 'role': 'subject'}], 'time_text': '月底'};
      ModelDaySummarizer v2() => ModelDaySummarizer(http, cfg, key: 'secret', model: defaultDaySummaryModel, v2: true);
      http.script.add(ok({..._out([_scene('吃火锅', ['c1.1'])]), 'others': [other(['c1.8'])]}));
      final a = await v2().summarize(input, beforeRequest: () async {});
      expect([a.items!['prompt'], (a.items!['others'] as List).single['title'], a.items!['warnings']], [daySummaryV2PromptVersion, '搬去杭州', isEmpty]);
      expect(((http.calls.single.body as Map)['messages'] as List).first, {'role': 'system', 'content': daySummaryV2Prompt});
      http.calls.clear();
      http.script.add(ok({..._out([_scene('吃火锅', ['c1.1'])]), 'others': [other([])]}));
      final b = await v2().summarize(input, beforeRequest: () async {});
      expect([http.calls.length, b.items!.containsKey('others')], [1, false]);
      expect((b.items!['warnings'] as List).single, startsWith('"他自己的事"没通过校验'));
      http.calls.clear();
      http.script
        ..add(ok({..._out([_scene('吃火锅', ['c1.99'])]), 'others': [other(['c1.8'])]}))
        ..add(ok({..._out([_scene('吃火锅', ['c1.1'])]), 'others': [other(['c1.8'])]}));
      final c = await v2().summarize(input, beforeRequest: () async {});
      expect([http.calls.length, (c.items!['others'] as List).length], [2, 1]);
    });

    test('卡片识别的请求体不变：2048、reasoning_effort none', () async {
      http.outcome = ok({'ok': true});
      await ModelExtractor(http, cfg, key: 'secret').extract('今天很好。', '2026-11-12T22:40:00+08:00');
      final body = http.calls.single.body as Map;
      expect([body['max_tokens'], body['reasoning_effort']], [2048, 'none']);
    });
  });
}
