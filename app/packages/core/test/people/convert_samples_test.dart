// 用固定样本检查 v14 → v15 升级（docs/extraction-retire-plan.md §2.1 第 1、2 块）：样本装进真正的 v14 库，执行升级，
// 升级后的表必须与当时和逐卡识别对拍通过的结果相同；没有转换的数据逐行不变。样本怎么来的见 support/convert_samples.dart。
import 'dart:convert';
import 'dart:io';

import 'package:drift/drift.dart' show driftRuntimeOptions;
import 'package:drift/native.dart';
import 'package:sqlite3/sqlite3.dart' show sqlite3;
import 'package:test/test.dart';
import 'package:timezone/data/latest.dart' as tzdata;
import 'package:zizhuan_core/assembly/assembly.dart';
import 'package:zizhuan_core/base/src/clock.dart';
import 'package:zizhuan_core/base/src/ids.dart';
import 'package:zizhuan_core/infra/src/db/store.dart';

import '../drift/app_db/generated/schema_v14.dart' show DatabaseAtV14;
import '../support/convert_samples.dart';
import '../support/v18_drop.dart';

void main() {
  setUpAll(() {
    tzdata.initializeTimeZones();
    driftRuntimeOptions.dontWarnAboutMultipleDatabases = true;
  });
  tearDownAll(() => driftRuntimeOptions.dontWarnAboutMultipleDatabases = false);

  final files = [for (final f in Directory(sampleDir).listSync().whereType<File>()) if (f.path.endsWith('.json')) f]
    ..sort((a, b) => a.path.compareTo(b.path));
  final samples = {for (final f in files) f.uri.pathSegments.last: jsonDecode(f.readAsStringSync()) as Map};

  test('样本覆盖到每一类结果', () {
    final expected = [for (final s in samples.values) s['expected'] as Map];
    int total(String key) => expected.fold(0, (n, e) => n + (e[key] as List).length);
    expect(samples.length, greaterThanOrEqualTo(22));
    expect(total('relations'), greaterThan(10));
    for (final key in ['card_people_state', 'card_person_refs', 'card_person_occurrences', 'card_person_segments', 'segment_local', 'relations']) {
      expect(total(key), isPositive, reason: key);
    }
    final occurrences = [for (final e in expected) ...(e['card_person_occurrences'] as List).cast<Map>()];
    expect({for (final o in occurrences) o['origin']}, {'mention', 'fact'});
    expect(occurrences.where((o) => o['origin'] == 'mention' && o['spans_json'] == '[]'), isNotEmpty, reason: '找不到位置的提及');
    final states = [for (final e in expected) ...(e['card_people_state'] as List).cast<Map>()];
    expect(states.where((s) => s['observation_id'] == null), isNotEmpty, reason: '没有转换的卡');
    expect([for (final e in expected) (e['rebuilt'] as Map).length].fold(0, (a, b) => a + b), greaterThan(20));
  });

  for (final MapEntry(key: name, value: sample) in samples.entries) {
    test('样本 $name：从 v14 升级，结果与对拍时相同，其余数据不变', () async {
      final raw = sqlite3.openInMemory();
      addTearDown(raw.close);
      final old = DatabaseAtV14(NativeDatabase.opened(raw, closeUnderlyingOnClose: false));
      await loadSample(old, sample);
      await old.close();
      expect(raw.userVersion, 14);

      final clock = FakeClock(sample['now_utc_ms'] as int);
      final db = assembledDb(NativeDatabase.opened(raw, closeUnderlyingOnClose: false), clock: clock);
      addTearDown(db.close);
      final s = assembledStore(db, clock, newId: sequentialIds('check'));
      final expected = sample['expected'] as Map;
      expect(await upgradedTables(s, sample), {...expected}..remove('rebuilt'));
      expect(raw.userVersion, greaterThanOrEqualTo(15));
      expect(await s.q('PRAGMA foreign_key_check'), isEmpty);

      // 没有转换的数据逐行不变；只换列名的、升级要收尾的分别核对
      final tables = (sample['tables'] as Map).cast<String, List>();
      Future<List<Row>> now(String table) => s.q('SELECT * FROM $table ORDER BY rowid');
      List<Map> without(List rows, String column) => [for (final r in rows.cast<Map>()) {...r}..remove(column)];
      for (final t in tables.keys.where((t) => !changedTables.contains(t) && !v18DroppedTables.contains(t))) {
        expect(await now(t), withoutV18Columns(t, tables[t]!), reason: t); // v18 删掉的表与列不比
      }
      expect([for (final r in await now('card_people')) {...r, 'run_id': r['observation_id']}..remove('observation_id')],
          tables['card_people'], reason: '人物结果逐行不变，只换了标识列的名字');
      expect(without(await now('card_person_overrides'), 'segment_local'), without(tables['card_person_overrides']!, 'segment_local'));
      final keys = {for (final r in tables['user_relations']!.cast<Map>()) r['relation_key']};
      expect([for (final r in await now('user_relations')) if (keys.contains(r['relation_key'])) r], withoutV18Columns('user_relations', tables['user_relations']!));
      expect(await s.q("SELECT name FROM sqlite_master WHERE type='table' AND name IN (${[for (final t in v18DroppedTables) "'$t'"].join(',')})"), isEmpty,
          reason: 'v18 删掉逐卡识别的表（大事、关系等在 v15 转换后已清空）');
      expect([for (final r in await now('processing_jobs')) if (r['kind'] == 'analyze_card') r['state']], everyElement(isIn(['done', 'dead', 'cancelled'])));

      // 待确认：仍有效的带上当前代际与标识，其它打开的都过期；已处理的不动
      final before = {for (final r in tables['pending_confirmations']!.cast<Map>()) r['id']: r};
      // 卡片的识别代际 v18 随列删除：用样本里升级前的卡片行
      final states = {for (final r in await now('card_people_state')) r['card_id']: r}, cards = {for (final r in tables['cards']!.cast<Map>()) r['id']: r};
      for (final r in await now('pending_confirmations')) {
        final was = before[r['id']]!, state = states[r['card_id']], card = cards[r['card_id']];
        if (was['state'] != 'open') {
          expect(r, was);
          continue;
        }
        final valid = const {'new_person', 'person_choice'}.contains(was['kind']) && state?['observation_id'] != null &&
            was['card_revision'] == card?['revision'] && was['generation'] == card?['analysis_generation'];
        expect(r['state'], valid ? 'open' : 'expired', reason: '${was['kind']} ${was['card_id']}');
        if (!valid) continue;
        expect(r['generation'], state!['generation']);
        expect(jsonDecode(r['payload_json'] as String),
            {...jsonDecode(was['payload_json'] as String) as Map, 'generation': state['generation'], 'observation_id': state['observation_id']});
      }

      // 升级后第一次重建：人物结果、待确认与纠正，都与当时逐卡识别重建的相同
      expect(await rebuiltResult(s), comparableRebuild(expected['rebuilt'] as Map));
    });
  }
}
