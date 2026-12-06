// 退役命令的撤销（docs/milestones-plan.md §7.3、extraction-retire-plan.md §7）：事件线与逐卡识别的事件命令一律拒绝（retired）、零写入；
// 旧的 AI 修改框（applyCardEdit）整条退役；仍在用的命令当年留下的退役行不恢复、不作废，也不进依赖图。
// 旧命令按当时写出的行直接造。全部虚构。
import 'dart:convert';

import 'package:drift/native.dart';
import 'package:test/test.dart';
import 'package:timezone/data/latest.dart' as tzdata;
import 'package:zizhuan_core/assembly/assembly.dart';
import 'package:zizhuan_core/base/src/clock.dart';
import 'package:zizhuan_core/base/src/ids.dart';
import 'package:zizhuan_core/infra/src/commands/command_log.dart';
import 'package:zizhuan_core/infra/src/db/database.dart';
import 'package:zizhuan_core/infra/src/db/store.dart';
import 'package:zizhuan_core/undo/src/undo.dart';

import '../support/people_source.dart';
import '../support/person_targets.dart';

void main() {
  setUpAll(tzdata.initializeTimeZones);
  late AppDb db;
  late Store s;
  late String card;
  const text = '昨天和小郝准备开题。';
  setUp(() async {
    db = assembledDb(NativeDatabase.memory());
    s = assembledStore(db, FakeClock(DateTime.utc(2026, 11, 19, 12).millisecondsSinceEpoch), newId: sequentialIds('retired'));
    card = await cardCommands(s).writeCard(text);
    await publishSource(s, card, extraction(text, [person('p', '小郝')], [[mention('p')]]));
  });
  tearDown(() => db.close());

  Matcher rejected(String reason) => throwsA(isA<CommandRejected>().having((e) => e.reason, 'reason', reason));
  Future<String> dump() async => jsonEncode({
        for (final t in await s.q("SELECT name FROM sqlite_master WHERE type='table' AND name NOT LIKE 'sqlite_%' AND name NOT GLOB 'search_index*' AND name<>'search_dirty' ORDER BY name"))
          t['name'] as String: await s.q('SELECT * FROM "${t['name']}" ORDER BY rowid'),
      });
  Future<String> logged(String kind) => s.tx(() => CommandJournal(s).record(kind, cardId: card, expectedRevision: 1, args: {'threadId': 't'}));
  Future<String> role(String value) async => personCorrections(s)
      .overrideMention(card, await rowTargets(s, await segmentKeys(s, card), 'alias:小郝'), role: value, expected: await versionOf(s, card));
  Future<String> roleNow() async => (await s.q('SELECT role FROM card_people WHERE card_id=?', [card])).single['role'] as String;

  // 旧命令写下的事件覆盖；[revokedBy] = 后来被这条命令作废；[migrated] = 升级时作废的（没有作废命令）
  Future<void> eventOverride(String origin, String kind, {String? revokedBy, bool migrated = false}) => s.x(
      'INSERT INTO user_overrides (id, card_id, base_revision, target_kind, operation, value_json, created_utc_ms, '
      "origin_command_id, revoked_utc_ms, revoked_by_command_id) VALUES (?, ?, 1, ?, 'set', '{}', 5, ?, ?, ?)",
      [s.newId(), card, kind, origin, revokedBy == null && !migrated ? null : 6, revokedBy]);
  Future<void> rule(String origin, String kind, String key, {String? revokedBy}) => s.x(
      'INSERT INTO rejection_rules (id, kind, rule_key, rejected_utc_ms, origin_command_id, revoked_utc_ms, revoked_by_command_id) VALUES (?, ?, ?, 5, ?, ?, ?)',
      [s.newId(), kind, key, origin, revokedBy == null ? null : 6, revokedBy]);
  Future<List<Row>> retiredRows() async => [
        ...await s.q('SELECT * FROM user_overrides ORDER BY id'),
        ...await s.q("SELECT * FROM rejection_rules WHERE kind<>'not_a_person' ORDER BY id"),
      ];

  test('退役命令：全部种类都拒绝，整个库一行不变；"含后续"也一样', () async {
    final ids = [for (final kind in retiredCommands) await logged(kind)];
    for (final (i, kind) in ['thread_link', 'event_time', 'event_summary', 'segmentation', 'milestone', 'relation'].indexed) {
      await eventOverride(ids[i], kind);
    }
    await rule(ids.first, 'new_thread', 't');
    final before = await dump();
    for (final id in ids) {
      await expectLater(UndoCommands(s).undo(id), rejected('retired'));
      await expectLater(UndoCommands(s).undo(id, includeLater: true), rejected('retired'));
    }
    expect(await dump(), before);
  });

  test('仍在用的命令（丢弃修改）当年还带着事件的行：人物部分照常撤回，事件的覆盖与退役的规则原样不动', () async {
    expect(await roleNow(), 'mentioned');
    final command = await role('participant');
    await s.x("UPDATE command_log SET kind='discardOverride' WHERE id=?", [command]);
    await eventOverride(command, 'event_summary'); // 这条命令当时建的
    await eventOverride(command, 'thread_link', migrated: true); // 同上，升级到 v13 时已作废
    for (final retired in ['thread_link', 'new_thread', 'milestone', 'relation']) {
      await rule(command, retired, 'new');
    }
    final earlier = await logged('linkThread');
    await eventOverride(earlier, 'thread_link', revokedBy: command); // 这条命令当时作废的：不复活
    await rule(earlier, 'relation', 'old', revokedBy: command);
    final rows = await retiredRows();
    await UndoCommands(s).undo(command);
    expect([await roleNow(), await retiredRows()], ['mentioned', rows]);
  });

  test('依赖只看有效的行：后来的退役命令接手过同一条事件覆盖或同键的退役规则，也不挡人物部分的撤销', () async {
    final seed = await logged('seed'), command = await role('participant');
    final later = await logged('rejectRelation');
    await eventOverride(command, 'event_summary', revokedBy: later);
    await rule(seed, 'relation', 'same', revokedBy: command);
    await rule(later, 'relation', 'same');
    final rows = await retiredRows();
    final undone = await UndoCommands(s).undo(command);
    expect([await roleNow(), await retiredRows()], ['mentioned', rows]);
    expect(jsonDecode((await s.q('SELECT args_json FROM command_log WHERE id=?', [undone])).single['args_json'] as String), containsPair('commandIds', [command]));
  });

  test('"不是人"的规则仍有效：照常作废和恢复，同键的后续照常构成依赖', () async {
    final first = await logged('seed'), second = await logged('resetOverrides'), third = await logged('seedLater');
    await rule(first, 'not_a_person', '小郝', revokedBy: second);
    await rule(third, 'not_a_person', '小郝');
    await expectLater(UndoCommands(s).undo(second), rejected('later_changes'));
    await UndoCommands(s).undo(second, includeLater: true);
    expect(await s.q("SELECT origin_command_id FROM rejection_rules WHERE kind='not_a_person' AND revoked_utc_ms IS NULL"), [{'origin_command_id': first}]);
    expect(await s.q('SELECT 1 FROM card_people WHERE card_id=?', [card]), isEmpty, reason: '规则恢复后按当前来源重建');
  });
}
