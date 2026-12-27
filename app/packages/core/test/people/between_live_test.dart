// "他们之间"的真实模型端到端（docs/autobiography-plan.md §7.2 验收）：App 真正的请求代码和提示词，把整本虚构日记（名字写对的）认人 → 他 / 她 →
// 每天读一遍 → 每一对写来龙去脉跑一遍，打印每条线。环境变量同 name_proof_live_test，用 tools/windows/proof_live.ps1 -Test between_live_test.dart。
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
import 'package:zizhuan_core/people/src/ai/person_network_model.dart';
import 'package:zizhuan_core/people/src/knowledge/archive.dart' show pairKeyOf;
import 'package:zizhuan_core/people/src/network/notes_jobs.dart' show noteDaysLeft;
import 'package:zizhuan_core/people/src/network/person_network.dart';

void main() {
  final env = Platform.environment, key = env['MODEL_SERVICE_API_KEY'] ?? '', url = env['PROOF_URL'] ?? '', name = env['PROOF_MODEL'] ?? '';
  final skip = key.trim().isEmpty || url.isEmpty || name.isEmpty ? '没有给密钥、地址或模型，不请求模型' : false;
  test('真实模型：他们之间', () async {
    tzdata.initializeTimeZones();
    driftRuntimeOptions.dontWarnAboutMultipleDatabases = true;
    final diary = jsonDecode(File('../../../lab/autobiography-exp/diary.json').readAsStringSync()) as Map;
    final http = ModelHttp();
    addTearDown(http.close);
    final cfg = ModelConfig(baseUrl: url, format: ApiFormat.values.byName(env['PROOF_FORMAT'] ?? 'messages'), model: name);

    Future<Map<String, String>> round(int n) async {
      final db = assembledDb(NativeDatabase.memory()), clock = FakeClock(DateTime.utc(2026, 10).millisecondsSinceEpoch), s = assembledStore(db, clock), people = peopleCommands(s);
      final idOf = <String, String>{}, groups = <String, List<String>>{};
      for (final p in (diary['people'] as List).cast<Map>()) {
        final id = idOf[p['name'] as String] = s.newId();
        await s.x('INSERT INTO people (id, display_name, palette_id, confirmed_utc_ms) VALUES (?, ?, 0, ?)', [id, p['name'], clock.ms++]);
        await people.setSingleField(id, '性别', p['gender'] as String);
        await people.setSingleField(id, '关系', p['relation'] as String);
        if ((p['group'] as String).isNotEmpty) (groups[p['group'] as String] ??= []).add(id);
      }
      for (final MapEntry(key: g, value: ids) in groups.entries) {
        await people.createGroup(g, personIds: ids, bond: (diary['bonds'] as Map)[g] as String);
      }
      for (final c in (diary['cards'] as List).cast<Map>()) {
        clock.ms = DateTime.parse('${c['date']}T${c['time']}:00Z').millisecondsSinceEpoch - 8 * 3600000;
        await cardCommands(s).writeCard(c['right'] as String);
      }
      clock.ms = DateTime.utc(2026, 12, 21).millisecondsSinceEpoch;
      // 四个人同时领任务；几步按次序来，和 App 里一样
      final bad = <String>[];
      Future<void> all(String step, Future<JobRunResult?> Function() next) => Future.wait([
            for (var w = 0; w < 5; w++)
              () async {
                for (var r = await next(); r != null; r = await next()) {
                  if (r != JobRunResult.done && r != JobRunResult.superseded) bad.add('$step $r');
                }
              }(),
          ]);
      final daily = ModelDayPeople(http, cfg, key: key), pron = pronounsModel(http, cfg, key: key, model: name), notes = dayNotesModel(http, cfg, key: key, model: name),
          story = pairStoryModel(http, cfg, key: key, model: name);
      await all('认人', () => dayPeopleRunner(s, daily).runNext());
      await all('他她', () => dayPronounsRunner(s, pron).runNext());
      await all('读一遍', () => dayNotesRunner(s, notes).runNext());
      await all('来龙去脉', () => pairStoryRunner(s, story).runNext());
      final net = await readNetwork(s, today: '2026-12-21');
      final text = [for (final r in await s.q('SELECT label, text FROM notes UNION ALL SELECT label, story || now FROM pair_stories')) ...r.values.cast<String>()];
      expect([for (final t in text) if (RegExp(r'(?<![A-Za-z])[PcbC]\d').hasMatch(t)) t], isEmpty, reason: '编号不进正文');
      final counts = {for (final r in await s.q('SELECT about, COUNT(*) AS n FROM notes GROUP BY about')) r['about']: r['n']};
      print('[proof] 第 $n 轮：记下 $counts，没读完 ${await noteDaysLeft(s)} 天，没成 $bad');
      for (final l in net.links) {
        if (l.told.isNotEmpty) print('[proof]   $n ${net.names[l.a]}、${net.names[l.b]}：${l.label}（${l.how}，${l.tone}，${l.now}）${l.story}');
      }
      final out = {for (final l in net.links) if (l.line != PairLine.faint) pairKeyOf(net.names[l.a]!, net.names[l.b]!): '${l.label}${l.told.isEmpty ? '（圈子）' : ''}'};
      await db.close();
      return out;
    }

    final rounds = await Future.wait([for (var i = 1; i <= int.parse(env['PROOF_ROUNDS'] ?? '1'); i++) round(i)]);
    final gold = {for (final r in (diary['relations'] as List).cast<List>()) pairKeyOf(r[0] as String, r[1] as String): r[2] as String};
    for (final k in {...gold.keys, ...rounds.expand((r) => r.keys)}) {
      print('[proof] $k 标准：${gold[k] ?? '（没有）'} → ${[for (final r in rounds) r[k] ?? '没有线'].join(' / ')}');
    }
    for (final (i, r) in rounds.indexed) {
      expect(gold.keys.where((k) => !r.containsKey(k)), isEmpty, reason: '第 ${i + 1} 轮少了线');
    }
  }, timeout: const Timeout(Duration(minutes: 8)), skip: skip);
}
