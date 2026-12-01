// 第 5 步的固定样本（docs/extraction-retire-plan.md §2.1 第 1 块）：v14 旧库的数据 + 已经与逐卡识别对拍通过的转换结果。
// 对拍要靠旧代码才能跑，删掉以后就靠这些样本检查升级。CONVERT_SAMPLES_UPDATE=1 时重新导出，平时核对样本没有过期。
// 来源：convert_parity_test.dart 里刚对拍通过的库；rules_ 开头的来自 card_people_source_migration_test.dart，
// 是直接写库的规则用例（状态、segment_local、关系），那里另外写明了期望结果。全部虚构。
import 'dart:convert';
import 'dart:io';

import 'package:drift/drift.dart' show GeneratedDatabase, Variable;
import 'package:test/test.dart';
import 'package:zizhuan_core/base/src/clock.dart';
import 'package:zizhuan_core/base/src/ids.dart';
import 'package:zizhuan_core/infra/src/db/store.dart';
import 'package:zizhuan_core/people/src/card_people_source_host.dart';
import 'package:zizhuan_core/people/src/db/card_people_source_migration.dart';

import 'convert_check.dart';

const sampleDir = 'test/people/convert_samples';

/// 样本里的 v14 表：转换、撤销和之后的重建会读的全部；搜索索引等能重建的不存。
const sampleTables = [
  'people', 'command_log', 'cards', 'card_revisions', 'analysis_runs', 'run_outputs', 'event_identities', 'fact_identities',
  'person_aliases', 'rejection_rules', 'user_relations', 'user_overrides', 'events', 'milestones', 'milestone_people', 'relations',
  'candidate_relations', 'card_person_overrides', 'card_people', 'pending_confirmations', 'processing_jobs',
];

/// 随服务地址、模型名变化的列（公开 CI 会替换地址）：换成固定值，转换不读它们。
Map<String, Object?> _fixed(String table, Row r) => switch (table) {
      'analysis_runs' => {...r, 'config_hash': 'sample', 'chat_model': null},
      'processing_jobs' => {...r, 'config_hash': null, 'idempotency_key': 'sample:${r['id']}'},
      _ => r,
    };

/// 按列名排好；标识列一律用 v15 的名字，换列名之后样本不用重写。
Map<String, Object?> _sorted(Row r, [Set<String> ignored = const {}]) => {
      for (final k in r.keys.toList()..sort())
        if (!ignored.contains(k)) k == 'run_id' ? 'observation_id' : k: r[k],
    };

/// 转换结果：新表的内容、被标上 segment_local 的纠正、要新建的关系，以及逐张卡首次重建后的人物结果。改动全部回滚。
Future<Map<String, Object?>> convertedResult(Store tested) {
  final s = Store(tested.db, FakeClock(tested.now), newId: sequentialIds('check'));
  return dryRun(s, () async {
    final converted = await convertCardPeople(s);
    final relations = [for (final r in await convertRelations(s)) {'a': r.a, 'b': r.b, 'kind': r.kind, 'directed': r.directed, 'period': r.period}];
    await writeConverted(s, converted);
    final out = <String, Object?>{
      for (final (table, order) in const [
        ('card_people_state', 'card_id'),
        ('card_person_refs', 'card_id, ordinal'),
        ('card_person_occurrences', 'card_id, ordinal'),
        ('card_person_segments', 'card_id, segment'),
      ])
        table: [for (final r in await s.q('SELECT * FROM $table ORDER BY $order')) _sorted(r)],
      'segment_local': [for (final r in await s.q('SELECT id FROM card_person_overrides WHERE segment_local=1 ORDER BY id')) r['id']],
      'relations': relations,
    };
    final rebuilt = <String, Object?>{};
    for (final c in converted.cards) {
      if (!await rebuildCardPeople(s, c.cardId)) continue; // 在回收站里
      rebuilt[c.cardId] = [
        for (final (table, where, ignored) in const [
          ('card_people', '', {'id'}),
          ('pending_confirmations', "AND kind IN ('new_person','person_choice')", <String>{}),
          ('card_person_overrides', '', <String>{}),
        ])
          for (final r in await s.q('SELECT * FROM $table WHERE card_id=? $where ORDER BY rowid', [c.cardId])) {'表': table, ..._sorted(r, ignored)},
      ];
    }
    // 重建时新建的行：id 换成同一个记号，原有行的 id 照样比较
    return (jsonDecode(jsonEncode({...out, 'rebuilt': rebuilt}).replaceAll(RegExp(r'\bcheck\d+\b'), '新建的行')) as Map).cast<String, Object?>();
  });
}

/// 导出或核对一份样本。[tested] 是转换前的旧库，调用前已经与旧代码对拍通过，或者断言过期望结果。
Future<void> checkSample(Store tested, String name) async {
  final sample = jsonDecode(jsonEncode({
    'now_utc_ms': tested.now,
    'tables': {
      for (final t in sampleTables) t: [for (final r in await tested.q('SELECT * FROM $t ORDER BY rowid')) _fixed(t, r)],
    },
    'expected': await convertedResult(tested),
  }));
  final file = File('$sampleDir/$name.json');
  if (Platform.environment['CONVERT_SAMPLES_UPDATE'] == '1') {
    file.createSync(recursive: true);
    file.writeAsStringSync('${const JsonEncoder.withIndent(' ').convert(sample)}\n');
    return;
  }
  expect(file.existsSync(), isTrue, reason: '没有样本 ${file.path}：用 CONVERT_SAMPLES_UPDATE=1 导出，核对后提交');
  expect(sample, jsonDecode(file.readAsStringSync()), reason: '样本 $name 过期了：转换结果或场景变了。转换器是冻结的，先弄清原因再决定要不要重新导出');
}

/// 把样本的旧数据写进一个空的 v14 库。
Future<void> loadSample(GeneratedDatabase old, Map sample) async {
  await old.customStatement('PRAGMA foreign_keys = OFF'); // 卡片与轮次互相引用，写完再一起核对
  for (final t in sampleTables) {
    for (final r in ((sample['tables'] as Map)[t] as List).cast<Map>()) {
      await old.customInsert('INSERT INTO $t (${r.keys.join(', ')}) VALUES (${List.filled(r.length, '?').join(', ')})',
          variables: [for (final v in r.values) Variable<Object>(v)]);
    }
  }
  expect((await old.customSelect('PRAGMA foreign_key_check').get()).map((r) => r.data), isEmpty, reason: '样本数据的引用不完整');
}
