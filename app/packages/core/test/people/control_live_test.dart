// "由你说了算"的真实模型核对（docs/control-plan.md §7）：和 AI 聊同路人几轮（一句话几段关系、听错的名字、不认识的人、纠正、闲聊），再按你说过的写来龙去脉。
// 人物虚构。环境变量同 name_proof_live_test，用 tools/windows/proof_live.ps1 -Test control_live_test.dart 跑；十来次请求。
import 'dart:async';
import 'dart:io';
import 'dart:math' as math;

import 'package:drift/native.dart';
import 'package:test/test.dart';
import 'package:timezone/data/latest.dart' as tzdata;
import 'package:zizhuan_core/assembly/assembly.dart';
import 'package:zizhuan_core/base/src/clock.dart';
import 'package:zizhuan_core/infra/src/ai/clients.dart';
import 'package:zizhuan_core/infra/src/ai/live_calls.dart';
import 'package:zizhuan_core/infra/src/ai/model_config.dart';
import 'package:zizhuan_core/infra/src/ai/model_route.dart' show modelRoute;
import 'package:zizhuan_core/infra/src/jobs/workers.dart';
import 'package:zizhuan_core/people/src/ai/person_network_model.dart';
import 'package:zizhuan_core/people/src/chat/people_chat.dart';
import 'package:zizhuan_core/people/src/network/pair_edit.dart';
import 'package:zizhuan_core/people/src/network/person_network.dart';

const _people = [('周航', '室友', '男'), ('唐梨', '朋友', '女'), ('程野', '高中同学', '男'), ('陆嘉言', '室友', '女'), ('许念', '表姐', '女'), ('沈牧之', '主编', '男'), ('苏以宁', '同事', '女'), ('杜衡', '合伙人', '男')];
const _said = [
  '周航和唐梨是情侣，他俩也是大学同学。陆佳言跟唐梨是合租的室友',
  '沈牧之、许念、苏以宁三个人是一个大学毕业的校友，苏以宁还是沈牧之带的徒弟',
  '程野跟小何以前是同事',
  '许念不光是我表姐，现在也是我同事了',
  '周航和唐梨上个月分手了，现在就是普通朋友',
  '你觉得他们里面谁认识的人最多？',
];

void main() {
  final env = Platform.environment, key = env['MODEL_SERVICE_API_KEY'] ?? '', url = env['PROOF_URL'] ?? '', name = env['PROOF_MODEL'] ?? '';
  final skip = key.trim().isEmpty || url.isEmpty || name.isEmpty ? '没有给密钥、地址或模型，不请求模型' : false;
  test('真实模型：和 AI 聊同路人、按你说的写来龙去脉', () async {
    tzdata.initializeTimeZones();
    final http = ModelHttp(streaming: true), db = assembledDb(NativeDatabase.memory()), clock = FakeClock(DateTime.utc(2026, 12, 21, 4).millisecondsSinceEpoch), s = assembledStore(db, clock);
    addTearDown(http.close);
    addTearDown(db.close);
    // 边写边收（docs/progress-plan.md §2）：每秒看一眼到哪一步了
    final seen = <String>{}, watch = Timer.periodic(const Duration(milliseconds: 250), (_) => seen.addAll([for (final c in liveCalls.now) '${c.task} ${c.phase.name}${c.chars > 0 ? ' 有字' : ''}']));
    addTearDown(watch.cancel);
    final cfg = ModelConfig(baseUrl: url, format: ApiFormat.values.byName(env['PROOF_FORMAT'] ?? 'messages'), model: name), people = peopleCommands(s), ids = <String, String>{};
    for (final (n, relation, gender) in _people) {
      final id = ids[n] = s.newId();
      await s.x('INSERT INTO people (id, display_name, palette_id, confirmed_utc_ms) VALUES (?, ?, 0, ?)', [id, n, clock.ms++]);
      await people.setFieldValues(id, '性别', [gender]);
      await people.setFieldValues(id, '关系', [relation]);
    }
    final chat = peopleChatModel(http, cfg, key: key, model: name);
    Future<void> say(String text, {(String, String)? about}) async {
      final sw = Stopwatch()..start(), out = await askPeopleChat(s, text, people: people, chat: chat, tzName: 'Asia/Shanghai', about: about);
      clock.ms += 60000;
      print('[proof] 我：$text\n[proof]   AI（${sw.elapsed.inSeconds} 秒）：${out.error ?? out.reply}');
      for (final g in out.got) {
        print('[proof]   ✦ ${g.text}');
      }
      expect(out.error, isNull);
    }

    for (final text in _said) {
      await say(text);
    }
    await say('他俩以前合开过咖啡馆，后来亏了钱闹掰了，去年又和好', about: (ids['程野']!, ids['杜衡']!));
    final stories = pairStoryRunner(s, pairStoryModel(http, cfg, key: key, model: name));
    // 按并发数量一起写（docs/progress-plan.md §7）
    final all = Stopwatch()..start(), workers = Workers(open: () => true, after: () async {}, limit: modelRoute.concurrency);
    var going = 0, most = 0, sum = 0;
    workers.start('network', () async {
      final sw = Stopwatch()..start();
      most = math.max(most, ++going);
      final r = await stories.runNext();
      going--;
      if (r != null) sum += sw.elapsedMilliseconds;
      if (r != null) print('[proof] 来龙去脉 $r ${sw.elapsedMilliseconds} 毫秒');
      return r != null;
    });
    await workers.drain();
    print('[proof] 并发 ${modelRoute.concurrency}：一起写用了 ${all.elapsedMilliseconds} 毫秒，一个个写要 $sum 毫秒，最多同时 $most 件');
    final net = await readNetwork(s, today: '2026-12-21'), words = await readPairWords(s);
    for (final l in net.links) {
      print('[proof] ${net.names[l.a]}、${net.names[l.b]}：${l.label}｜${l.now}｜${l.story}｜说过 ${[for (final w in words[l.id]?.says ?? const []) w.text]}');
    }
    print('[proof] 许念 和你：${[for (final r in await s.q("SELECT value FROM person_fields WHERE person_id=? AND label='关系' AND revoked_utc_ms IS NULL", [ids['许念']])) r['value']]}');
    print('[proof] 看得到的步骤 ${seen.toList()..sort()}');
    expect(seen, contains('people_chat writing 有字'));
    expect(net.between(ids['周航']!, ids['唐梨']!)!.labels, isNot(contains('情侣')));
  }, skip: skip, timeout: const Timeout(Duration(minutes: 10)));
}
