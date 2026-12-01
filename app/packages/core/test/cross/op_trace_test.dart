// 操作轨迹对比（docs/architecture.md §6 第 2 批的主要防线）：用虚构数据、假时钟、顺序 ID 跑一串固定操作，
// 每一步后对全部表（含搜索索引）按行排序取指纹，与金标准 op_trace.golden.json 比较。
// 重构只允许"行为不变"：任何一步、任何一张表的内容变了，这个测试就失败，并把两边的行写到临时目录便于对照。
// 有意改变行为时（不是第 2 批），用 OP_TRACE_UPDATE=1 重新生成金标准，并在提交说明里写明原因。
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:drift/native.dart';
import 'package:test/test.dart';
import 'package:timezone/data/latest.dart' as tzdata;
import 'package:zizhuan_core/base/src/clock.dart';
import 'package:zizhuan_core/base/src/ids.dart';
import 'package:zizhuan_core/day/src/day_summary_jobs.dart';
import 'package:zizhuan_core/day/src/day_summary_runner.dart';
import 'package:zizhuan_core/infra/src/ai/model_config.dart';
import 'package:zizhuan_core/infra/src/db/store.dart';
import 'package:zizhuan_core/legacy/extraction/src/corrections/corrections.dart';
import 'package:zizhuan_core/legacy/extraction/src/corrections/undo.dart';
import 'package:zizhuan_core/legacy/extraction/src/pipeline/runner.dart';
import 'package:zizhuan_core/time/src/commands/big_events.dart';
import 'package:zizhuan_core/people/src/commands/people.dart';
import 'package:zizhuan_core/time/src/commands/time_blocks.dart';

import '../day/day_summary_test.dart' show FakeSummarizer;
import '../legacy/extraction/pipeline_test.dart' show FakeExtractor;
import '../people/people_test.dart' show extraction, person, mention;
import '../support/convert_check.dart';
import 'package:zizhuan_core/assembly/assembly.dart';

const _golden = 'test/cross/op_trace.golden.json';

void main() {
  setUpAll(tzdata.initializeTimeZones);

  test('操作轨迹：每一步后的全部表与金标准一致', () async {
    final schema = jsonDecode(File('../../../lab/model-contract/extract_v3.schema.json').readAsStringSync()) as Map;
    final db = assembledDb(NativeDatabase.memory());
    final clock = FakeClock(DateTime.utc(2026, 11, 14, 6).millisecondsSinceEpoch); // 上海 14:00
    final s = assembledStore(db, clock, newId: sequentialIds('n'));
    final fx = FakeExtractor();
    final runner = Runner(s, fx, schema);
    final cards = cardCommands(s), people = peopleCommands(s), bigEvents = BigEventCommands(s);
    final fix = CorrectionCommands(s), undo = UndoCommands(s), time = TimeCommands(s);
    final day = DaySummaryRunner(s, FakeSummarizer());
    // 识别配置写成固定的虚构值：任务与轮次的 config_hash 不随默认服务地址变（公开 CI 快照会替换地址）。
    await s.x('INSERT INTO settings(name,value_json) VALUES (?,?)', [
      ModelConfig.settingName,
      jsonEncode(const ModelConfig(baseUrl: 'https://model.example.invalid/v1', format: ApiFormat.chat, model: 'trace-model').toJson()),
    ]);

    Future<int> rev(String id) async => (await s.q('SELECT revision FROM cards WHERE id=?', [id])).single['revision'] as int;
    Future<String> firstEvent(String card) async =>
        (await s.q('SELECT event_key FROM events WHERE card_id=? ORDER BY ordinal LIMIT 1', [card])).single['event_key'] as String;
    Future<void> drain() async {
      while (await runner.runNext() != null) {}
    }

    Future<void> step() async => clock.advance(const Duration(minutes: 7));
    late String a, b;
    late TimeUndo bigBlockUndo;
    late TimeUndo blockUndo;
    String? summaryCmd;

    const textA = '昨天晚上和小张吃火锅。他说下周五去面试。';
    const textA2 = '昨天晚上和小张吃火锅。他说下周五去北京面试。';
    const textB = '下午和小张在图书馆查资料。';
    Map withTime(Map raw) {
      ((raw['events'] as List).first as Map)['time_mentions'] = [
        {'surface': '昨天晚上', 'occurrence': 1, 'role': 'when', 'target': 'event'},
      ];
      return raw;
    }

    final steps = <String, Future<void> Function()>{
      '写卡 A 并识别（新人物待确认）': () async {
        fx.script.add((t) => (error: null, raw: withTime(extraction(t, [person('p1', '小张')], [[mention('p1', 'participant')], []]))));
        a = await cards.writeCard(textA);
        await drain();
      },
      '确认小张为新人物': () async {
        final p = (await s.q("SELECT id, generation FROM pending_confirmations WHERE card_id=? AND state='open'", [a])).single;
        await people.confirmPerson(p['id'] as String, const NewPerson(), generation: p['generation'] as int);
        await drain();
      },
      '写卡 B 并识别（已知别名自动关联）': () async {
        fx.script.add((t) => (error: null, raw: extraction(t, [person('p1', '小张')], [[mention('p1', 'participant')]])));
        b = await cards.writeCard(textB);
        await drain();
      },
      '改 A 的正文并重新识别': () async {
        fx.script.add((t) => (error: null, raw: withTime(extraction(t, [person('p1', '小张')], [[mention('p1', 'participant')], []]))));
        await cards.editCard(a, textA2, expectedRevision: await rev(a));
        await drain();
      },
      '改 B 的输入时间（跨到前一天）并重新识别': () async {
        fx.script.add((t) => (error: null, raw: extraction(t, [person('p1', '小张')], [[mention('p1', 'participant')]])));
        await cards.editInputTime(b, DateTime.utc(2026, 11, 13, 9).millisecondsSinceEpoch, expectedRevision: await rev(b));
        await drain();
      },
      '纠正 A 第一件事的概括': () async {
        summaryCmd = await fix.overrideSummary(a, await firstEvent(a), '和小张吃火锅');
      },
      '撤销概括纠正': () async {
        await undo.undo(summaryCmd!);
      },
      '建大事，补一段属于它的时间块': () async {
        final (id, _) = await bigEvents.create('找实习', color: 0xFF0F83DE, startedDate: '2026-11-14');
        final start = DateTime.utc(2026, 11, 14, 3).millisecondsSinceEpoch; // 上海 11:00
        (_, bigBlockUndo) = await time.createBlock(title: '投简历', startUtcMs: start, endUtcMs: start + 3600000, tz: 'Asia/Shanghai', bigEventId: id);
      },
      '撤销那段时间块': () async {
        await time.undo(bigBlockUndo);
      },
      '补一段时间块，改它，再删掉并撤销删除': () async {
        final start = DateTime.utc(2026, 11, 14, 1).millisecondsSinceEpoch; // 上海 9:00
        final (id, _) = await time.createBlock(title: '写论文', categoryId: 'tc-study', startUtcMs: start, endUtcMs: start + 5400000, tz: 'Asia/Shanghai');
        await time.updateBlock(id, title: '写论文第三章', categoryId: 'tc-study', startUtcMs: start, endUtcMs: start + 7200000, bigEventId: null);
        blockUndo = await time.deleteBlock(id);
        await time.undo(blockUndo);
      },
      '整理 11/14 这一天': () async {
        await enqueueDaySummaries(s, manual: '2026-11-14');
        while (await day.runNext() != null) {}
      },
      '删除 B': () async => cards.deleteCard(b),
      '恢复 B': () async => cards.restoreCard(b),
      '重新识别 A': () async {
        fx.script.add((t) => (error: null, raw: withTime(extraction(t, [person('p1', '小张')], [[mention('p1', 'participant')], []]))));
        await cards.reanalyze(a);
        await drain();
      },
      '再删 B 并彻底删除': () async {
        await cards.deleteCard(b);
        await cards.purgeCard(b);
      },
    };

    final actual = <String, Map<String, String>>{};
    final full = <String, Map<String, List<String>>>{};
    var i = 0;
    for (final e in steps.entries) {
      await step();
      await e.value();
      await checkPeopleConversion(s); // 第 5 步对拍：改动全部回滚，不影响轨迹
      final name = '${(++i).toString().padLeft(2, '0')} ${e.key}';
      final rows = await _dump(s);
      full[name] = rows;
      actual[name] = {for (final t in rows.entries) t.key: '${t.value.length}:${sha256.convert(utf8.encode(t.value.join('\n'))).toString().substring(0, 16)}'};
    }
    await db.close();

    final f = File(_golden);
    if (Platform.environment['OP_TRACE_UPDATE'] == '1' || !f.existsSync()) {
      f.writeAsStringSync(const JsonEncoder.withIndent(' ').convert(actual));
      if (Platform.environment['OP_TRACE_UPDATE'] != '1') fail('金标准不存在，已生成 $_golden；确认后提交，再跑一次');
      return;
    }
    final golden = (jsonDecode(f.readAsStringSync()) as Map).map((k, v) => MapEntry(k as String, (v as Map).cast<String, String>()));
    final diffs = <String>[];
    for (final st in {...golden.keys, ...actual.keys}) {
      final g = golden[st] ?? const {}, a2 = actual[st] ?? const {};
      for (final t in {...g.keys, ...a2.keys}) {
        if (g[t] != a2[t]) diffs.add('$st / $t：金标准 ${g[t]}，现在 ${a2[t]}');
      }
    }
    if (diffs.isNotEmpty) {
      final out = File('${Directory.systemTemp.path}/op_trace_actual.json')..writeAsStringSync(const JsonEncoder.withIndent(' ').convert(full));
      fail('操作轨迹与金标准不一致（${diffs.length} 处），全部行已写到 ${out.path}：\n${diffs.take(30).join('\n')}');
    }
  });
}

/// 建库时写入的预设时间分类用真实时钟记时间（不经 Store），每次不同：比对时遮掉。
Map<String, Object?> _normalize(String table, Map<String, Object?> r) =>
    table == 'time_categories' && r['preset_key'] != null ? {...r, 'created_utc_ms': 0, 'updated_utc_ms': 0} : r;

/// 全部用户表（含 FTS 内容）按行排序后的 JSON；FTS 的影子表不算。
Future<Map<String, List<String>>> _dump(Store s) async {
  final tables = await s.q(
      "SELECT name FROM sqlite_master WHERE type='table' AND name NOT LIKE 'sqlite_%' AND name NOT LIKE 'search_index_%' ORDER BY name");
  final out = <String, List<String>>{};
  for (final t in tables) {
    final name = t['name'] as String;
    final rows = await s.q('SELECT * FROM "$name"');
    out[name] = [for (final r in rows) jsonEncode(Map.fromEntries(_normalize(name, r).entries.toList()..sort((x, y) => x.key.compareTo(y.key))))]..sort();
  }
  return out;
}
