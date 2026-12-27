// 名字校对的真实模型端到端（docs/autobiography-plan.md §7.1）：App 真正的请求代码和提示词，把整本虚构日记写一张认一张跑一遍（lab/autobiography-exp/diary.json：
// 38 张卡、45 处听错的名字、5 个容易误改的词）。环境变量给了密钥才跑：MODEL_SERVICE_API_KEY、PROOF_URL（到 /v1）、PROOF_MODEL、PROOF_FORMAT（messages / chat /
// responses）、PROOF_ROUNDS（跑几轮）。用 tools/windows/proof_live.ps1。
import 'dart:convert';
import 'dart:io';

import 'package:drift/drift.dart' show driftRuntimeOptions;
import 'package:drift/native.dart';
import 'package:test/test.dart';
import 'package:timezone/data/latest.dart' as tzdata;
import 'package:zizhuan_core/assembly/assembly.dart';
import 'package:zizhuan_core/base/src/clock.dart';
import 'package:zizhuan_core/infra/src/ai/clients.dart';
import 'package:zizhuan_core/infra/src/ai/model_config.dart';
import 'package:zizhuan_core/infra/src/jobs/job_queue.dart';
import 'package:zizhuan_core/people/src/ai/day_people_model.dart';
import 'package:zizhuan_core/people/src/commands/people.dart';
import 'package:zizhuan_core/people/src/proof/card_fixes.dart';

void main() {
  final env = Platform.environment, key = env['MODEL_SERVICE_API_KEY'] ?? '', url = env['PROOF_URL'] ?? '', name = env['PROOF_MODEL'] ?? '';
  final skip = key.trim().isEmpty || url.isEmpty || name.isEmpty ? '没有给密钥、地址或模型，不请求模型' : false;
  for (var round = 1; round <= int.parse(env['PROOF_ROUNDS'] ?? '1'); round++) {
    test('真实模型 第 $round 轮', () async {
      tzdata.initializeTimeZones();
      driftRuntimeOptions.dontWarnAboutMultipleDatabases = true;
      final diary = jsonDecode(File('../../../lab/autobiography-exp/diary.json').readAsStringSync()) as Map;
      final http = ModelHttp();
      addTearDown(http.close);
      final model = ModelDayPeople(http, ModelConfig(baseUrl: url, format: ApiFormat.values.byName(env['PROOF_FORMAT'] ?? 'messages'), model: name), key: key);
      final days = <String, List<Map>>{};
      for (final c in (diary['cards'] as List).cast<Map>()) {
        (days[c['date'] as String] ??= []).add(c);
      }
      final right = <String>[], asked = <String>[], missed = <String>[], wrong = <String>[], failed = <String>[];

      // 每天一个库（认识的人一样），一天里写一张认一张，前面的卡已经改好
      Future<void> run(String date, List<Map> cards) async {
        final db = assembledDb(NativeDatabase.memory()), clock = FakeClock(DateTime.parse('${date}T00:00:00Z').millisecondsSinceEpoch - 1000000000), s = assembledStore(db, clock);
        final people = peopleCommands(s);
        for (final p in (diary['people'] as List).cast<Map>()) {
          final id = s.newId();
          await s.x('INSERT INTO people (id, display_name, palette_id, confirmed_utc_ms) VALUES (?, ?, 0, ?)', [id, p['name'], clock.ms++]);
          await people.setSingleField(id, '性别', p['gender'] as String);
          await people.setSingleField(id, '关系', p['relation'] as String);
        }
        for (final c in cards) {
          clock.ms = DateTime.parse('${date}T${c['time']}:00Z').millisecondsSinceEpoch - 8 * 3600000;
          final id = await cardCommands(s).writeCard(c['said'] as String);
          clock.ms += 60000;
          final r = await dayPeopleRunner(s, model).runNext();
          if (r != JobRunResult.done) {
            failed.add('$date ${c['time']} $r ${(await s.q('SELECT last_error_class FROM processing_jobs ORDER BY rowid DESC LIMIT 1')).single.values}');
            continue;
          }
          final marks = (await readCardFixes(s, [id]))[id] ?? const <CardFix>[], gold = {for (final n in (c['names'] as List).cast<List>()) n[0] as String: n[1] as String};
          for (final MapEntry(key: heard, value: should) in gold.entries) {
            final f = marks.where((f) => f.heard == heard).firstOrNull;
            (f == null ? missed : f.state == 'asked' ? asked : f.written == should ? right : wrong).add('$heard→${f?.written ?? '没动'}（该是$should）');
          }
          for (final f in marks) {
            expect(f.reason, isNot(matches(RegExp(r'P\d'))), reason: '理由里不能有档案编号');
            if (!gold.containsKey(f.heard) && f.state == 'applied') wrong.add('${f.heard}→${f.written}（不该动：${f.reason}）');
            if (!gold.containsKey(f.heard) && f.state == 'asked') asked.add('${f.heard}（多问的）');
          }
        }
        await db.close();
      }

      final todo = days.entries.toList();
      await Future.wait([
        for (var w = 0; w < 8; w++)
          () async {
            while (todo.isNotEmpty) {
              final d = todo.removeAt(0);
              await run(d.key, d.value);
            }
          }(),
      ]);
      print('[proof] $name 第 $round 轮：直接改对 ${right.length}，问 ${asked.length} $asked，漏 ${missed.length} $missed，改错 ${wrong.length} $wrong，请求没成 ${failed.length} $failed');
      expect(wrong, isEmpty);
    }, timeout: const Timeout(Duration(minutes: 6)), skip: skip);
  }
}
