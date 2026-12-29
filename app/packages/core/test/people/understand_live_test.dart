// "读懂一次，到处用"的真实模型端到端（docs/understand-once-plan.md §7）：App 真正的请求代码和提示词，把 lab/understand-exp 的虚构日记
// 从写卡片一路做到画像、自画像、当天整理。先对"他 / 她"（有标准答案），再把账本、画像、自画像、每天的一句话存到 PROOF_DUMP/understand.json 给人看。
// 虚构日记里最难的是 10-09 那张长独白：往事夹在流水账里、他 / 她乱写、转述、梦、刷到的内容都有。用 tools/windows/proof_live.ps1 -Test understand_live_test.dart。
import 'dart:convert';
import 'dart:io';

import 'package:drift/native.dart';
import 'package:test/test.dart';
import 'package:timezone/data/latest.dart' as tzdata;
import 'package:zizhuan_core/assembly/assembly.dart';
import 'package:zizhuan_core/assembly/redo.dart' show pumpRedo, upgradeUnderstanding;
import 'package:zizhuan_core/base/src/clock.dart';
import 'package:zizhuan_core/day/src/ai/day_summarizer.dart';
import 'package:zizhuan_core/day/src/day_summary_runner.dart';
import 'package:zizhuan_core/infra/src/ai/clients.dart';
import 'package:zizhuan_core/infra/src/ai/model_config.dart';
import 'package:zizhuan_core/infra/src/ai/model_route.dart' show modelAttemptListener, modelRoute;
import 'package:zizhuan_core/infra/src/jobs/job_queue.dart';
import 'package:zizhuan_core/people/src/ai/day_people_model.dart';
import 'package:zizhuan_core/people/src/ai/person_network_model.dart';
import 'package:zizhuan_core/people/src/network/ledger.dart';
import 'package:zizhuan_core/people/src/pronouns/pronoun_read.dart';
import 'package:zizhuan_core/people/src/self/chapters.dart';

const _tz = 'Asia/Shanghai';

void main() {
  final env = Platform.environment, key = env['MODEL_SERVICE_API_KEY'] ?? '', url = env['PROOF_URL'] ?? '', name = env['PROOF_MODEL'] ?? '', dir = env['PROOF_DUMP'] ?? '';
  final skip = key.trim().isEmpty || url.isEmpty || name.isEmpty || dir.isEmpty ? '没有给密钥、地址、模型或存放目录，不请求模型' : false;
  test('真实模型：读懂一次，到处用', () async {
    tzdata.initializeTimeZones();
    modelRoute.concurrency = 4;
    addTearDown(modelRoute.reset);
    final attempts = <String>[], watch = Stopwatch()..start();
    modelAttemptListener = (a) => attempts.add('${a.error?.name ?? '好'} ${(a.ms / 1000).round()}秒 出${a.outputTokens}');
    addTearDown(() => modelAttemptListener = null);
    void say(String text) => print('[proof] ${watch.elapsed.inSeconds}秒 $text');
    final world = jsonDecode(File('../../../lab/understand-exp/world.json').readAsStringSync()) as Map, http = ModelHttp(streaming: true);
    addTearDown(http.close);
    final cfg = ModelConfig(baseUrl: url, format: ApiFormat.values.byName(env['PROOF_FORMAT'] ?? 'messages'), model: name);
    final clock = FakeClock(DateTime.utc(2026, 9).millisecondsSinceEpoch), s = assembledStore(assembledDb(NativeDatabase.memory()), clock);
    addTearDown(s.db.close);
    await s.x("INSERT INTO people (id, display_name, palette_id, is_self, confirmed_utc_ms) VALUES ('me','我',0,1,1)");
    for (final p in (world['people'] as List).cast<Map>()) {
      final id = s.newId();
      await s.x('INSERT INTO people (id, display_name, palette_id, confirmed_utc_ms) VALUES (?, ?, 0, ?)', [id, p['name'], clock.ms++]);
      await peopleCommands(s).setFieldValues(id, '性别', [p['gender'] as String]);
      if ((p['to_me'] as String).isNotEmpty) await peopleCommands(s).setFieldValues(id, '关系', [p['to_me'] as String]);
    }
    final gold = <String, Map>{};
    for (final c in (world['cards'] as List).cast<Map>()) {
      clock.ms = DateTime.parse('${c['date']}T${c['time']}:00Z').millisecondsSinceEpoch - 8 * 3600000;
      gold[await cardCommands(s).writeCard(c['text'] as String)] = c;
    }
    clock.ms = DateTime.utc(2026, 10, 18, 4).millisecondsSinceEpoch;
    await upgradeUnderstanding(s, tzName: _tz); // 和升级时走同一条路

    final bad = <String>[];
    final steps = <String, Future<JobRunResult?> Function()>{
      '认人': dayPeopleRunner(s, ModelDayPeople(http, cfg, key: key)).runNext,
      '他她': dayPronounsRunner(s, pronounsModel(http, cfg, key: key, model: name)).runNext,
      '记账': dayNotesRunner(s, dayNotesModel(http, cfg, key: key, model: name)).runNext,
      '来龙去脉': pairStoryRunner(s, pairStoryModel(http, cfg, key: key, model: name), web: peopleWebModel(http, cfg, key: key, model: name)).runNext,
      '当天': DaySummaryRunner(s, ModelDaySummarizer(http, cfg, key: key, model: name, v2: true)).runNext,
      '画像': personPortraitRunner(s, portraitModel(http, cfg, key: key, model: name), selfModel: selfPortraitModel(http, cfg, key: key, model: name),
          proof: portraitProofModel(http, cfg, key: key, model: name), tzName: _tz).runNext,
    };
    // 像 App 里那样：各种活各做各的，做完一件就往前推一步
    for (var idle = 0; idle < 6;) {
      final moved = await pumpRedo(s, tzName: _tz);
      final did = await Future.wait([
        for (final MapEntry(key: step, value: next) in steps.entries)
          for (var w = 0; w < (step == '画像' ? 3 : 2); w++)
            () async {
              final r = await next();
              if (r != null && r != JobRunResult.done && r != JobRunResult.superseded && !(step == '当天' && r == JobRunResult.waiting)) bad.add('$step $r');
              return r;
            }(),
      ]);
      idle = moved || did.any((r) => r != null) ? 0 : idle + 1;
      if (idle > 1) clock.ms += 600000; // 没成的过几分钟会自己再试
    }
    say('做完，没成 $bad；请求 ${attempts.length} 次：${attempts.where((a) => !a.startsWith('好')).toList()}；最慢 ${(attempts.map((a) => int.parse(RegExp(r'(\d+)秒').firstMatch(a)![1]!)).toList()..sort()).last} 秒');

    var right = 0, total = 0;
    final wrong = <String>[];
    for (final MapEntry(key: id, value: c) in gold.entries) {
      final got = {for (final n in (await readCardPronouns(s, [id]))[id] ?? const <CardPronounNote>[]) n.at: n};
      for (final g in (c['gold'] as List).cast<Map>()) {
        final want = {...(g['who'] as List)}, n = got[g['at']], have = n == null ? {'漏了'} : n.nobody ? <Object?>{} : {...n.name.split('、')}, text = c['text'] as String, at = g['at'] as int;
        total++;
        if (want.length == have.length && want.containsAll(have)) {
          right++;
        } else {
          wrong.add('${text.substring(at < 10 ? 0 : at - 10, at + 1)} 应 $want 得 $have');
        }
      }
    }
    say('他 / 她 $right/$total：$wrong');
    for (final r in await s.q('SELECT kind, subject_id, state, last_error_class FROM processing_jobs WHERE last_error_class IS NOT NULL')) {
      say('出过错：${r.values.join(' ')}');
    }
    final names = await ledgerNames(s), book = await readLedger(s);
    final portraits = {for (final r in await s.q('SELECT p.display_name AS n, q.portrait_json AS j FROM person_portraits q JOIN people p ON p.id = q.person_id')) r['n'] as String: jsonDecode(r['j'] as String)};
    File('$dir/understand.json').writeAsStringSync(const JsonEncoder.withIndent(' ').convert({
      '账': [for (final (i, e) in book.indexed) ledgerLine('$i', e, names)],
      '丢掉的': [for (final r in await s.q('SELECT logical_date, dropped_json FROM relation_days')) '${r['logical_date']} ${r['dropped_json']}'],
      '画像': portraits,
      '自画像': [for (final r in await s.q('SELECT portrait_json FROM self_portraits')) jsonDecode(r['portrait_json'] as String)],
      '一路走来': [for (final c in await readChapters(s)) '${c.from}~${c.to ?? ''} ${c.title}：${c.text}'],
      '他们之间': [for (final r in await s.q("SELECT a.display_name AS a, b.display_name AS b, q.label, q.story FROM pair_stories q JOIN people a ON a.id=q.a_person_id JOIN people b ON b.id=q.b_person_id")) '${r['a']}、${r['b']}：${r['label']}｜${r['story']}'],
      '每天': {for (final r in await s.q('SELECT logical_date, items_json FROM day_summaries')) r['logical_date'] as String: (jsonDecode(r['items_json'] as String) as Map)['overview']['text']},
      '每天几条': {for (final r in await s.q('SELECT logical_date, kind, COUNT(*) AS n FROM day_scenes GROUP BY 1, 2')) '${r['logical_date']} ${r['kind']}': r['n']},
    }));
    say('账 ${book.length} 件，重的 ${book.where((e) => e.heavy).length} 件；画像 ${portraits.length} 份');
    expect(right / total, greaterThan(.85));
    expect([for (final e in book) if (e.heavy) e.text].join(), allOf(contains('工作室'), contains('爸')), reason: '两件大事都要在账上，而且够重');
    expect(jsonEncode((portraits['韩磊'] as Map)['heavy'] ?? portraits['韩磊']), contains('客户'), reason: '最重的事一直传到画像里');
  }, timeout: const Timeout(Duration(minutes: 12)), skip: skip);
}
