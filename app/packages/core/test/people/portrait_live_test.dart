// 画像新写法和"我"的真实模型端到端（docs/autobiography-plan.md §7.3 验收）：App 真正的请求代码和提示词，用整本虚构日记（名字写对的）。
// 先把日记读完（认人 → 他 / 她 → 每天读一遍 → 每一对的来龙去脉），分两份存到 PROOF_DUMP 目录：half.db 读到 12 月 6 日，whole.db 读完；有了就直接用。
// 再每个画像模型（PROOF_PORTRAIT，逗号分开）先在读到一半的上面写、剩下的日记补进来再更新一次，看没变的段落有没有原样留着；-Rounds 2 时另外在读完的上面直接写一份。
// 写出来的存成 <模型>-whole.json / <模型>-half.json / <模型>-update.json。没给 PROOF_PORTRAIT 就只把材料存成 inputs.json。
// 用 tools/windows/proof_live.ps1 -Test portrait_live_test.dart。
import 'dart:convert';
import 'dart:io';

import 'package:drift/drift.dart' show driftRuntimeOptions;
import 'package:drift/native.dart';
import 'package:sqlite3/sqlite3.dart' hide Row;
import 'package:test/test.dart';
import 'package:timezone/data/latest.dart' as tzdata;
import 'package:zizhuan_core/assembly/assembly.dart';
import 'package:zizhuan_core/base/src/clock.dart';
import 'package:zizhuan_core/infra/src/ai/clients.dart';
import 'package:zizhuan_core/infra/src/ai/envelope.dart' show ProviderErrorKind;
import 'package:zizhuan_core/infra/src/ai/model_call.dart' show ModelReply;
import 'package:zizhuan_core/infra/src/ai/model_config.dart';
import 'package:zizhuan_core/infra/src/ai/model_route.dart' show modelAttemptListener, modelRoute;
import 'package:zizhuan_core/infra/src/db/store.dart';
import 'package:zizhuan_core/infra/src/jobs/job_queue.dart';
import 'package:zizhuan_core/people/src/ai/day_people_model.dart';
import 'package:zizhuan_core/people/src/ai/person_network_model.dart';
import 'package:zizhuan_core/people/src/network/notes_jobs.dart' show noteDaysLeft;
import 'package:zizhuan_core/people/src/network/person_network.dart' show readNetwork;
import 'package:zizhuan_core/people/src/portrait/portrait_input.dart' show readPortraitInput;
import 'package:zizhuan_core/people/src/portrait/portrait_jobs.dart';
import 'package:zizhuan_core/people/src/self/chapters.dart';
import 'package:zizhuan_core/people/src/self/self_input.dart';

const _tz = 'Asia/Shanghai', _people = ['程野', '沈牧之', '杜衡'], _until = '2026-12-06';

void main() {
  final env = Platform.environment, key = env['MODEL_SERVICE_API_KEY'] ?? '', url = env['PROOF_URL'] ?? '', small = env['PROOF_MODEL'] ?? '', dir = env['PROOF_DUMP'] ?? '';
  final skip = key.trim().isEmpty || url.isEmpty || small.isEmpty || dir.isEmpty ? '没有给密钥、地址、模型或存放目录，不请求模型' : false;
  test('真实模型：画像和"我"', () async {
    tzdata.initializeTimeZones();
    driftRuntimeOptions.dontWarnAboutMultipleDatabases = true;
    modelRoute.concurrency = 5; // 几份同时写；App 里同一个服务最多同时 2 个
    addTearDown(modelRoute.reset);
    // 每次实际请求的结果（哪个模型、错在哪、几秒、出了多少 token）：看失败率用
    final attempts = <String>[];
    modelAttemptListener = (a) => attempts.add('${a.model} ${a.error?.name ?? '好'} ${(a.ms / 1000).round()}秒 出${a.outputTokens}');
    addTearDown(() => modelAttemptListener = null);
    final diary = jsonDecode(File('../../../lab/autobiography-exp/diary.json').readAsStringSync()) as Map, cards = (diary['cards'] as List).cast<Map>();
    ModelConfig config(String model) => ModelConfig(baseUrl: url, format: ApiFormat.values.byName(env['PROOF_FORMAT'] ?? 'messages'), model: model);
    void say(String text) => print('[proof] $text');
    Directory(dir).createSync(recursive: true);

    /// 内存里的一份库（Windows 上直接用文件库，测试进程会中途停掉）。
    Future<Database> copy(Database from) async {
      final mine = sqlite3.openInMemory();
      await from.backup(mine, nPage: -1).drain<void>();
      return mine;
    }

    Store open(Database d, String day) => assembledStore(assembledDb(NativeDatabase.opened(d)), FakeClock(DateTime.parse('${day}T04:00:00Z').millisecondsSinceEpoch));

    /// 写进这些卡片，读完。
    Future<void> learn(Database d, String day, Iterable<Map> some, {bool people = false}) async {
      final clock = FakeClock(DateTime.utc(2026, 10).millisecondsSinceEpoch), s = assembledStore(assembledDb(NativeDatabase.opened(d, closeUnderlyingOnClose: false)), clock), http = ModelHttp();
      if (people) {
        final edit = peopleCommands(s), groups = <String, List<String>>{};
        for (final p in (diary['people'] as List).cast<Map>()) {
          final id = s.newId();
          await s.x('INSERT INTO people (id, display_name, palette_id, confirmed_utc_ms) VALUES (?, ?, 0, ?)', [id, p['name'], clock.ms++]);
          await edit.setFieldValues(id, '性别', [p['gender'] as String]);
          await edit.setFieldValues(id, '关系', [p['relation'] as String]);
          if ((p['group'] as String).isNotEmpty) (groups[p['group'] as String] ??= []).add(id);
        }
        for (final MapEntry(key: g, value: ids) in groups.entries) {
          await edit.createGroup(g, personIds: ids, bond: (diary['bonds'] as Map)[g] as String);
        }
      }
      for (final c in some) {
        clock.ms = DateTime.parse('${c['date']}T${c['time']}:00Z').millisecondsSinceEpoch - 8 * 3600000;
        await cardCommands(s).writeCard(c['right'] as String);
      }
      clock.ms = DateTime.parse('${day}T04:00:00Z').millisecondsSinceEpoch;
      final cfg = config(small), daily = ModelDayPeople(http, cfg, key: key), pron = pronounsModel(http, cfg, key: key, model: small);
      final notes = dayNotesModel(http, cfg, key: key, model: small), story = pairStoryModel(http, cfg, key: key, model: small);
      for (final (step, next) in <(String, Future<JobRunResult?> Function())>[('认人', dayPeopleRunner(s, daily).runNext), ('他她', dayPronounsRunner(s, pron).runNext), ('读一遍', dayNotesRunner(s, notes).runNext), ('来龙去脉', pairStoryRunner(s, story).runNext)]) {
        final bad = <String>[], watch = Stopwatch()..start();
        await Future.wait([
          for (var w = 0; w < 2; w++)
            () async {
              for (var r = await next(); r != null; r = await next()) {
                if (r != JobRunResult.done && r != JobRunResult.superseded) bad.add('$r');
              }
            }(),
        ]);
        final kinds = <String, int>{};
        for (final a in attempts) {
          kinds.update(a.split(' ')[1], (n) => n + 1, ifAbsent: () => 1);
        }
        say('$day $step ${watch.elapsed.inSeconds} 秒，没成 $bad；请求 ${attempts.length} 次 $kinds');
        attempts.clear();
      }
      final n = await selfProgress(s);
      say('$day 关于我的条目 ${n.notes} 条、${n.days} 天，没读完 ${await noteDaysLeft(s)} 天');
      http.close();
      await s.db.close();
    }

    Future<Database> saved(String name, Future<Database> Function() make) async {
      final file = File('$dir/$name.db');
      if (!file.existsSync()) {
        final d = await make();
        final out = sqlite3.open('${file.path}.tmp');
        await d.backup(out, nPage: -1).drain<void>();
        out.close();
        File('${file.path}.tmp').renameSync(file.path);
        return d;
      }
      final from = sqlite3.open(file.path, mode: OpenMode.readOnly), d = await copy(from);
      from.close();
      return d;
    }

    final half = await saved('half', () async {
      final d = sqlite3.openInMemory();
      await learn(d, '2026-12-07', cards.where((c) => (c['date'] as String).compareTo(_until) <= 0), people: true);
      return d;
    });
    final whole = await saved('whole', () async {
      final d = await copy(half);
      await learn(d, '2026-12-21', cards.where((c) => (c['date'] as String).compareTo(_until) > 0));
      return d;
    });

    // 没给画像模型：只把真正发出去的材料存下来（对照实验用），不请求
    if ((env['PROOF_PORTRAIT'] ?? '').isEmpty) {
      final s = open(await copy(whole), '2026-12-21'), net = await readNetwork(s, today: '2026-12-21'), out = <String, Object>{};
      for (final r in await s.q('SELECT id, display_name FROM people WHERE is_self = 0')) {
        if (_people.contains(r['display_name'])) out[r['display_name'] as String] = (await readPortraitInput(s, r['id'] as String, net))!.message;
      }
      await enqueueSelfPortrait(s, tzName: _tz, force: true); // 顺带建好"我"这个人物
      out['我'] = (await readSelfInput(s, tzName: _tz))!.message;
      File('$dir/inputs.json').writeAsStringSync(const JsonEncoder.withIndent(' ').convert(out));
      say('材料存到 inputs.json');
      await s.db.close();
      return;
    }

    /// 写自画像和三个人的画像，存成文件，返回写出来的行。
    Future<Map<String, List<Row>>> write(Store s, String model, String name) async {
      final http = ModelHttp(), cfg = config(model), bad = <String>[], times = <int>[], calls = <Map>[];
      StructuredTaskModel tap(String step, ModelStructuredTask m) => _Tap(step, (env['PROOF_RELAY'] ?? '').isEmpty ? m : _Relay(env['PROOF_RELAY']!, m), calls);
      final runner = personPortraitRunner(s, tap('写', portraitModel(http, cfg, key: key, model: model)), selfModel: tap('写我', selfPortraitModel(http, cfg, key: key, model: model)),
          proof: tap('校对', portraitProofModel(http, cfg, key: key, model: model)), tzName: _tz);
      expect(await enqueueSelfPortrait(s, tzName: _tz, force: true), isTrue, reason: '$name 自画像没排上');
      final ids = {for (final r in await s.q('SELECT id, display_name FROM people WHERE is_self = 0')) if (_people.contains(r['display_name'])) r['id'] as String: r['display_name'] as String};
      await enqueuePortraits(s, tzName: _tz, force: true, people: ids.keys.toList());
      for (;;) {
        final watch = Stopwatch()..start(), r = await runner.runNext();
        if (r == null) break;
        times.add(watch.elapsed.inSeconds);
        if (r != JobRunResult.done) bad.add('$r');
      }
      File('$dir/$model-$name-calls.json').writeAsStringSync(const JsonEncoder.withIndent(' ').convert(calls));
      String result(Map c) => c['error'] as String? ?? switch ((c['raw'] as Map?)?['edits']) { final List l => '改 ${l.length} 处', _ => '好' };
      say('$model $name 每次请求：${[for (final c in calls) '${c['step']} ${c['seconds']} 秒 ${result(c)}'].join('；')}');
      final rows = {for (final t in const ['person_portraits', 'self_portraits', 'chapters']) t: await s.q('SELECT * FROM $t')};
      File('$dir/$model-$name.json').writeAsStringSync(const JsonEncoder.withIndent(' ').convert({
        for (final r in rows['person_portraits']!) ids[r['person_id']]!: jsonDecode(r['portrait_json'] as String),
        '我': [for (final r in rows['self_portraits']!) jsonDecode(r['portrait_json'] as String)],
        '一路走来': [for (final c in await readChapters(s)) {'title': c.title, 'from': c.from, 'to': c.to, 'text': c.text, 'sealed': c.sealed, 'basis': [for (final b in c.basis) '${b.date} ${b.quote}']}],
      }));
      say('$model $name：每份 $times 秒，没成 $bad，写成 ${rows['person_portraits']!.length} 个人、${rows['self_portraits']!.length} 份自画像、${rows['chapters']!.length} 段');
      final text = jsonEncode([for (final r in [...rows['person_portraits']!, ...rows['self_portraits']!]) _texts(jsonDecode(r['portrait_json'] as String)), [for (final r in rows['chapters']!) '${r['title']}${r['text']}']]);
      final codes = RegExp(r'(?<![A-Za-z0-9])[cnumCNUMPp]\d{1,3}(?!\d)').allMatches(text).map((m) => m[0]).toSet();
      if (codes.isNotEmpty) say('$model $name 正文里有编号：$codes');
      http.close();
      return rows;
    }

    await Future.wait([
      for (final model in env['PROOF_PORTRAIT']!.split(',')) ...[
        if (env['PROOF_ROUNDS'] == '2') () async {
          final s = open(await copy(whole), '2026-12-21');
          await write(s, model, 'whole');
          await s.db.close();
        }(),
        () async {
          final a = open(await copy(half), '2026-12-07'), rows = await write(a, model, 'half');
          await a.db.close();
          final b = open(await copy(whole), '2026-12-21');
          for (final MapEntry(key: t, value: l) in rows.entries) {
            for (final r in l) {
              await b.x('INSERT INTO $t (${r.keys.join(',')}) VALUES (${List.filled(r.length, '?').join(',')})', r.values.toList());
            }
          }
          await write(b, model, 'update');
          await b.db.close();
        }(),
      ],
    ]);
  }, timeout: const Timeout(Duration(minutes: 40)), skip: skip);
}

/// 不直接发请求：写成文件，等 VPS 上的 lab/autobiography-exp/relay.py 调 VPS 本机的模型服务、把回复写回来（网关不可用时用）。
class _Relay implements StructuredTaskModel {
  _Relay(this.dir, this.inner);
  static var _n = 0;
  final String dir;
  final ModelStructuredTask inner;
  @override
  bool get hasCredentials => true;
  @override
  String get model => inner.model;
  @override
  Future<ModelReply> request(List<Map<String, Object?>> messages, {required Future<void> Function() beforeRequest}) async {
    await beforeRequest();
    final id = '${DateTime.now().millisecondsSinceEpoch}-${_n++}', reply = File('$dir/$id.reply.json');
    File('$dir/$id.tmp').writeAsStringSync(jsonEncode({'model': model, 'system': inner.prompt, 'schema': inner.schema, 'messages': messages, 'max_tokens': inner.maxTokens}));
    File('$dir/$id.tmp').renameSync('$dir/$id.request.json');
    for (var i = 0; i < 1200; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 500));
      if (!reply.existsSync()) continue;
      final raw = (jsonDecode(reply.readAsStringSync()) as Map)['raw'];
      return raw is Map ? (error: null, raw: raw) : (error: ProviderErrorKind.unavailable, raw: null);
    }
    return (error: ProviderErrorKind.timeout, raw: null);
  }
}

/// 记下每次请求的样子：哪一步、几秒、出错的种类或交回来的原样（对着看草稿和校对稿）。
class _Tap implements StructuredTaskModel {
  _Tap(this.step, this.inner, this.calls);
  final String step;
  final StructuredTaskModel inner;
  final List<Map> calls;
  @override
  bool get hasCredentials => inner.hasCredentials;
  @override
  String get model => inner.model;
  @override
  Future<ModelReply> request(List<Map<String, Object?>> messages, {required Future<void> Function() beforeRequest}) async {
    final watch = Stopwatch()..start(), r = await inner.request(messages, beforeRequest: beforeRequest);
    calls.add({'step': messages.length > 1 ? '$step（返修）' : step, 'seconds': watch.elapsed.inSeconds, 'error': r.error?.name, 'raw': r.raw is Map ? r.raw : null, if (messages.length > 1) 'why': messages.last['content']});
    return r;
  }
}

/// 画像里给人看的字（不含依据和人物 id）。
List<String> _texts(Object? v) => switch (v) {
      final Map m => [for (final MapEntry(:key, :value) in m.entries) if (!const {'cards', 'said', 'basis', 'seen', 'own', 'id', 'kind'}.contains(key) && !(key == 'person' && value is String)) ..._texts(value)],
      final List l => [for (final x in l) ..._texts(x)],
      final String s => [s],
      _ => const [],
    };
