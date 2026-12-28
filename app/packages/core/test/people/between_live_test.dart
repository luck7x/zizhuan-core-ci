// "他们之间"的真实模型端到端（docs/autobiography-plan.md §7.2 验收）：App 真正的请求代码和提示词，把整本虚构日记（名字写对的）认人 → 他 / 她 →
// 每天读一遍 → 每一对写来龙去脉跑一遍，打印每条线。环境变量同 name_proof_live_test，用 tools/windows/proof_live.ps1 -Test between_live_test.dart。
// 前两步（认人、他 / 她）只跑一次，每轮从那份内存库复制一份再跑（Windows 上用文件库，测试进程会中途停掉）。
// PROOF_DUMP 给了路径就把每天读一遍真正发出去的输入存下来（lab/autobiography-exp/e4_app.py 拿它调提示词），存完就停。
import 'dart:convert';
import 'dart:io';

import 'package:drift/drift.dart' show driftRuntimeOptions;
import 'package:drift/native.dart';
import 'package:sqlite3/sqlite3.dart';
import 'package:test/test.dart';
import 'package:timezone/data/latest.dart' as tzdata;
import 'package:zizhuan_core/assembly/assembly.dart';
import 'package:zizhuan_core/base/src/clock.dart';
import 'package:zizhuan_core/infra/src/ai/clients.dart';
import 'package:zizhuan_core/infra/src/ai/model_config.dart';
import 'package:zizhuan_core/infra/src/jobs/job_queue.dart';
import 'package:zizhuan_core/people/src/ai/day_people_model.dart';
import 'package:zizhuan_core/people/src/ai/person_network_model.dart';
import 'package:zizhuan_core/people/src/knowledge/archive.dart' show addCircles, pairKeyOf, readArchive;
import 'package:zizhuan_core/people/src/network/notes_input.dart' show readNotesInput;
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

    final bad = <String>[], base = sqlite3.openInMemory(), only = env['PROOF_DAY'] ?? ''; // 只跑这一天的卡片（改提示词时快一点）
    addTearDown(base.close);
    // App 对同一个服务最多同时发 2 个请求，多开几个人领任务也只是排队
    Future<void> all(String step, Future<JobRunResult?> Function() next) => Future.wait([
          for (var w = 0; w < 2; w++)
            () async {
              for (var r = await next(); r != null; r = await next()) {
                if (r != JobRunResult.done && r != JobRunResult.superseded) bad.add('$step $r');
              }
            }(),
        ]);

    {
      final db = assembledDb(NativeDatabase.opened(base, closeUnderlyingOnClose: false)), clock = FakeClock(DateTime.utc(2026, 10).millisecondsSinceEpoch), s = assembledStore(db, clock), people = peopleCommands(s);
      final groups = <String, List<String>>{};
      for (final p in (diary['people'] as List).cast<Map>()) {
        final id = s.newId();
        await s.x('INSERT INTO people (id, display_name, palette_id, confirmed_utc_ms) VALUES (?, ?, 0, ?)', [id, p['name'], clock.ms++]);
        await people.setFieldValues(id, '性别', [p['gender'] as String]);
        await people.setFieldValues(id, '关系', [p['relation'] as String]);
        if ((p['group'] as String).isNotEmpty) (groups[p['group'] as String] ??= []).add(id);
      }
      for (final MapEntry(key: g, value: ids) in groups.entries) {
        await people.createGroup(g, personIds: ids, bond: (diary['bonds'] as Map)[g] as String);
      }
      for (final c in (diary['cards'] as List).cast<Map>().where((c) => only.isEmpty || c['date'] == only)) {
        clock.ms = DateTime.parse('${c['date']}T${c['time']}:00Z').millisecondsSinceEpoch - 8 * 3600000;
        await cardCommands(s).writeCard(c['right'] as String);
      }
      clock.ms = DateTime.utc(2026, 12, 21).millisecondsSinceEpoch;
      final daily = ModelDayPeople(http, cfg, key: key), pron = pronounsModel(http, cfg, key: key, model: name);
      await all('认人', () => dayPeopleRunner(s, daily).runNext());
      await all('他她', () => dayPronounsRunner(s, pron).runNext());
      await db.close();
      print('[proof] 认人和"他 / 她"做完，没成 $bad');
    }

    if (env['PROOF_DUMP'] case final String path when path.isNotEmpty) {
      final s = assembledStore(assembledDb(NativeDatabase.opened(base, closeUnderlyingOnClose: false)), FakeClock(DateTime.utc(2026, 12, 21).millisecondsSinceEpoch)), out = <Object>[];
      for (final r in await s.q('SELECT DISTINCT record_date FROM cards ORDER BY record_date')) {
        final input = (await readNotesInput(s, r['record_date'] as String))!, archive = await readArchive(s, include: input.people);
        await addCircles(s, archive);
        out.add({'date': input.date, 'message': input.userMessage(archive), 'people': {for (final p in archive.people) p.key: p.name},
          'cards': {for (final c in input.cards) c.key: {'text': c.text, 'people': [for (final id in c.people.keys) archive.byId[id]!.key]}}});
      }
      File(path).writeAsStringSync(const JsonEncoder.withIndent(' ').convert(out));
      print('[proof] 输入存到 $path');
      return;
    }

    Future<Map<String, String>> round(int n) async {
      final mine = sqlite3.openInMemory();
      await base.backup(mine, nPage: -1).drain<void>();
      final db = assembledDb(NativeDatabase.opened(mine)), s = assembledStore(db, FakeClock(DateTime.utc(2026, 12, 21).millisecondsSinceEpoch));
      final notes = dayNotesModel(http, cfg, key: key, model: name), story = pairStoryModel(http, cfg, key: key, model: name);
      await all('读一遍', () => dayNotesRunner(s, notes).runNext());
      for (final r in await s.q("SELECT n.logical_date, pa.display_name AS a, pb.display_name AS b, n.label, n.text FROM notes n JOIN people pa ON pa.id = n.a_person_id "
          'JOIN people pb ON pb.id = n.b_person_id ORDER BY n.logical_date')) {
        print('[proof]   $n 记 ${r['logical_date']} ${r['a']}、${r['b']}（${r['label']}）${r['text']}');
      }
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

    final rounds = [for (var i = 1; i <= int.parse(env['PROOF_ROUNDS'] ?? '1'); i++) await round(i)];
    final gold = {for (final r in (diary['relations'] as List).cast<List>()) pairKeyOf(r[0] as String, r[1] as String): r[2] as String};
    for (final k in {...gold.keys, ...rounds.expand((r) => r.keys)}) {
      print('[proof] $k 标准：${gold[k] ?? '（没有）'} → ${[for (final r in rounds) r[k] ?? '没有线'].join(' / ')}');
    }
    if (only.isNotEmpty) return;
    for (final (i, r) in rounds.indexed) {
      expect(gold.keys.where((k) => !r.containsKey(k)), isEmpty, reason: '第 ${i + 1} 轮少了线');
    }
  }, timeout: const Timeout(Duration(minutes: 15)), skip: skip);
}
