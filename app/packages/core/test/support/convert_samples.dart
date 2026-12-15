// 第 5 步的固定样本（docs/extraction-retire-plan.md §2.1 第 1 块）：v14 旧库的数据 + 当时与逐卡识别对拍通过的转换结果和首次重建结果。
// 旧代码已删除，样本不能再重新导出；转换器是冻结的，结果变了就是改错了。来源：对拍的固定场景与随机种子（提交 e8c1353）；
// rules_ 开头的是直接写库的规则用例（状态、segment_local、关系）。全部虚构。
import 'dart:convert';
import 'package:drift/drift.dart' show GeneratedDatabase, Variable;
import 'package:test/test.dart';
import 'package:zizhuan_core/infra/src/db/store.dart';
import 'package:zizhuan_core/people/src/projection/card_people_rebuild.dart';

const sampleDir = 'test/people/convert_samples';

/// 样本里的 v14 表：转换、撤销和之后的重建会读的全部；搜索索引等能重建的不存。
const sampleTables = [
  'people', 'command_log', 'cards', 'card_revisions', 'analysis_runs', 'run_outputs', 'event_identities', 'fact_identities',
  'person_aliases', 'rejection_rules', 'user_relations', 'user_overrides', 'events', 'milestones', 'milestone_people', 'relations',
  'candidate_relations', 'card_person_overrides', 'card_people', 'pending_confirmations', 'processing_jobs',
];

Map<String, Object?> _sorted(Row r, [Set<String> ignored = const {}]) => {
      for (final k in r.keys.toList()..sort())
        if (!ignored.contains(k)) k: r[k],
    };

/// 升级后逐张卡首次重建的结果，与样本 expected 的 rebuilt 同样的形状。[s] 的新 id 要是 check 开头：新建的行换成同一个记号，
/// 原有行的 id 照样比较。会改库，放在其它核对之后。
Future<Map<String, Object?>> rebuiltResult(Store s) async {
  final out = <String, Object?>{};
  for (final st in await s.q('SELECT * FROM card_people_state WHERE observation_id IS NOT NULL ORDER BY card_id')) {
    final id = st['card_id'] as String;
    if (!await s.tx(() => rebuildCardPeople(s, id))) continue; // 在回收站里
    for (final r in await s.q("SELECT * FROM pending_confirmations WHERE card_id=? AND kind IN ('new_person','person_choice') AND state='open'", [id])) {
      final payload = jsonDecode(r['payload_json'] as String) as Map;
      expect([r['generation'], payload['generation'], payload['observation_id']], [st['generation'], st['generation'], st['observation_id']],
          reason: '待确认要带当前的代际与标识');
    }
    out[id] = [
      for (final (table, where, ignored) in const [
        ('card_people', '', {'id'}),
        ('pending_confirmations', "AND kind IN ('new_person','person_choice')", <String>{}),
        ('card_person_overrides', '', <String>{}),
      ])
        for (final r in await s.q('SELECT * FROM $table WHERE card_id=? $where ORDER BY rowid', [id])) {'表': table, ..._sorted(r, ignored)},
    ];
  }
  return comparableRebuild(jsonDecode(jsonEncode(out).replaceAll(RegExp(r'\bcheck\d+\b'), '新建的行')) as Map);
}

/// 待确认里随实现变化、另外核对的部分先去掉：代际与标识（[rebuiltResult] 核对）；升级与重建各自的过期时刻只比较有没有。
Map<String, Object?> comparableRebuild(Map rebuilt) => {
      for (final MapEntry(key: card, value: rows) in rebuilt.entries)
        card as String: [
          for (final r in (rows as List).cast<Map>())
            r['表'] != 'pending_confirmations'
                ? r
                : {
                    ...{...r}..remove('generation'),
                    'payload_json': (jsonDecode(r['payload_json'] as String) as Map)..remove('generation')..remove('observation_id'),
                    'resolved_utc_ms': r['resolved_utc_ms'] != null,
                  },
        ],
    };

/// 升级会改动的表，其余逐行不变。
const changedTables = {
  'card_people', 'card_person_overrides', 'user_relations', 'milestones', 'milestone_people', 'relations', 'candidate_relations',
  'pending_confirmations', 'processing_jobs',
};

/// 升级后的表，与样本的 expected 同样的形状（不含首次重建）。
Future<Map<String, Object?>> upgradedTables(Store s, Map sample) async {
  final old = {for (final r in ((sample['tables'] as Map)['user_relations'] as List).cast<Map>()) r['relation_key']};
  return {
    // v23 起 card_person_refs 多了 hint_person_id（模型对到的档案里的人）：旧卡转换不填，样本定稿时还没有这一列
    for (final (table, order) in _sourceTables)
      table: [for (final r in await s.q('SELECT * FROM $table ORDER BY $order')) _sorted(table == 'card_person_refs' ? ({...r}..remove('hint_person_id')) : r)],
    'segment_local': [for (final r in await s.q('SELECT id FROM card_person_overrides WHERE segment_local=1 ORDER BY id')) r['id']],
    'relations': [
      for (final r in await s.q('SELECT * FROM user_relations ORDER BY rowid'))
        if (!old.contains(r['relation_key']))
          {'a': r['a_person_id'], 'b': r['b_person_id'], 'kind': r['kind'], 'directed': r['directed'], 'period': r['period']},
    ],
  };
}

const _sourceTables = [
  ('card_people_state', 'card_id'),
  ('card_person_refs', 'card_id, ordinal'),
  ('card_person_occurrences', 'card_id, ordinal'),
  ('card_person_segments', 'card_id, segment'),
];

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
