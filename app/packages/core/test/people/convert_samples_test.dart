// 用固定样本检查转换（docs/extraction-retire-plan.md §2.1 第 1 块）：把样本装进真正的 v14 库，转换结果必须与对拍通过时相同。
// 不依赖逐卡识别的代码。E2 的升级步骤写好后，这里改成真正执行 v14 → v15 升级，再核对升级后的表。
import 'dart:convert';
import 'dart:io';

import 'package:drift/drift.dart' show driftRuntimeOptions;
import 'package:drift/native.dart';
import 'package:sqlite3/sqlite3.dart';
import 'package:test/test.dart';
import 'package:timezone/data/latest.dart' as tzdata;
import 'package:zizhuan_core/assembly/assembly.dart';
import 'package:zizhuan_core/base/src/clock.dart';

import '../drift/app_db/generated/schema_v14.dart' show DatabaseAtV14;
import '../support/convert_samples.dart';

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
    test('样本 $name：从 v14 库转换，结果与对拍时相同', () async {
      final raw = sqlite3.openInMemory();
      addTearDown(raw.close);
      final old = DatabaseAtV14(NativeDatabase.opened(raw, closeUnderlyingOnClose: false));
      await loadSample(old, sample);
      await old.close();
      expect(raw.userVersion, 14);

      final db = assembledDb(NativeDatabase.opened(raw, closeUnderlyingOnClose: false));
      addTearDown(db.close);
      final s = assembledStore(db, FakeClock(sample['now_utc_ms'] as int));
      expect(await convertedResult(s), sample['expected']);
    });
  }
}
