// 操作轨迹对比（docs/architecture.md §6 第 2 批的主要防线）：用虚构数据、假时钟、顺序 ID 跑一串固定操作，
// 每一步后对全部表（含搜索索引）按行排序取指纹，与金标准 op_trace.golden.json 比较。
// 重构只允许"行为不变"：任何一步、任何一张表的内容变了，这个测试就失败，并把两边的行写到临时目录便于对照。
// 有意改变行为时（不是第 2 批），用 OP_TRACE_UPDATE=1 重新生成金标准，并在提交说明里写明原因。
// 2026-12：第 5 步换成按天认人，金标准重新生成（逐卡识别、事件纠正的步骤换成认人与人物纠正）。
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
import 'package:zizhuan_core/undo/src/undo.dart';
import 'package:zizhuan_core/time/src/commands/big_events.dart';
import 'package:zizhuan_core/people/src/commands/people.dart';
import 'package:zizhuan_core/time/src/commands/time_blocks.dart';

import '../day/day_summary_test.dart' show FakeSummarizer;
import '../people/day_people_runner_test.dart' show FakePeople;
import '../support/person_targets.dart';
import 'package:zizhuan_core/people/src/people_card_collaborator.dart' show recognizeCardPeople;
import 'package:zizhuan_core/people/src/projection/card_people_source.dart' show currentCardPeople;
import 'package:zizhuan_core/assembly/assembly.dart';

const _golden = 'test/cross/op_trace.golden.json';

void main() {
  setUpAll(tzdata.initializeTimeZones);

  test('操作轨迹：每一步后的全部表与金标准一致', () async {
    final db = assembledDb(NativeDatabase.memory());
    final clock = FakeClock(DateTime.utc(2026, 11, 14, 6).millisecondsSinceEpoch); // 上海 14:00
    final s = assembledStore(db, clock, newId: sequentialIds('n'));
    final cards = cardCommands(s), people = peopleCommands(s), bigEvents = BigEventCommands(s);
    final undo = UndoCommands(s), time = TimeCommands(s);
    final model = FakePeople(), recognizer = dayPeopleRunner(s, model);
    final day = DaySummaryRunner(s, FakeSummarizer());
    // 模型配置写成固定的虚构值，不随默认服务地址变（公开 CI 快照会替换地址）。
    await s.x('INSERT INTO settings(name,value_json) VALUES (?,?)', [
      ModelConfig.settingName,
      jsonEncode(const ModelConfig(baseUrl: 'https://model.example.invalid/v1', format: ApiFormat.chat, model: 'trace-model').toJson()),
    ]);

    Future<int> rev(String id) async => (await s.q('SELECT revision FROM cards WHERE id=?', [id])).single['revision'] as int;
    /// 马上认这张卡的人，模型回答"小张，一起"；按天认人的真实执行者发布。
    Future<void> recognize(String card) async {
      await recognizeCardPeople(s, card);
      model.replies.add((ids) => {'cards': [for (final id in ids) {'card': id, 'people': [{'name': '小张', 'note': '', 'role': 'with'}]}]});
      while (await recognizer.runNext() != null) {}
    }

    Future<void> step() async => clock.advance(const Duration(minutes: 7));
    late String a, b;
    late TimeUndo bigBlockUndo;
    late TimeUndo blockUndo;
    String? roleCmd;

    const textA = '昨天晚上和小张吃火锅。他说下周五去面试。';
    const textA2 = '昨天晚上和小张吃火锅。他说下周五去北京面试。';
    const textB = '下午和小张在图书馆查资料。';
    final steps = <String, Future<void> Function()>{
      '写卡 A 并认人（新人物待确认）': () async {
        a = await cards.writeCard(textA);
        await recognize(a);
      },
      '确认小张为新人物': () async {
        final p = (await s.q("SELECT id, generation FROM pending_confirmations WHERE card_id=? AND state='open'", [a])).single;
        await people.confirmPerson(p['id'] as String, const NewPerson(), generation: p['generation'] as int);
      },
      '写卡 B 并认人（已知别名自动关联）': () async {
        b = await cards.writeCard(textB);
        await recognize(b);
      },
      '改 A 的正文并重新认人': () async {
        await cards.editCard(a, textA2, expectedRevision: await rev(a));
        await recognize(a);
      },
      '改 B 的输入时间（跨到前一天）并重新认人': () async {
        await cards.editInputTime(b, DateTime.utc(2026, 11, 13, 9).millisecondsSinceEpoch, expectedRevision: await rev(b));
        await recognize(b);
      },
      '把 A 里的小张改成"只是提到"': () async {
        final card = (await s.q('SELECT * FROM cards WHERE id=?', [a])).single, source = (await currentCardPeople(s, card))!;
        roleCmd = await personCorrections(s).overrideMention(a, await rowTargets(s, source.content.evidenceKeys, 'alias:小张'),
            role: 'mentioned', expected: source.version);
      },
      '撤销这次修改': () async {
        await undo.undo(roleCmd!);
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
      '重新认人 A': () async => recognize(a),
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
