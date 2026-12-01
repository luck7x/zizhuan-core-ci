// 事件线退役后的旧命令撤销（docs/milestones-plan.md §7.3）：纯事件线命令拒绝（retired）、零写入；混合命令只逆仍有效的部分；
// 切段的撤销不被同卡后来的纯事件线命令挡住；事件线的人工覆盖与拒绝规则不恢复、不作废。旧命令按当时写出的行直接造。全部虚构。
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
import 'package:zizhuan_core/legacy/extraction/src/ai/extract_v3_assets.dart';
import 'package:zizhuan_core/legacy/extraction/src/corrections/corrections.dart';
import 'package:zizhuan_core/legacy/extraction/src/corrections/undo.dart';
import 'package:zizhuan_core/legacy/extraction/src/pipeline/runner.dart';

import '../pipeline_test.dart' show FakeExtractor, fakeV3;
import '../../../support/convert_check.dart';

void main() {
  setUpAll(tzdata.initializeTimeZones);
  late AppDb db;
  late Store s;
  late CorrectionCommands corrections;
  late String card, event;
  const text = '昨天准备开题，找实习。';
  setUp(() async {
    db = assembledDb(NativeDatabase.memory());
    s = assembledStore(db, FakeClock(DateTime.utc(2026, 11, 19, 12).millisecondsSinceEpoch), newId: sequentialIds('retired'));
    corrections = CorrectionCommands(s);
    final fx = FakeExtractor()..script.add((t) => (error: null, raw: fakeV3(t)));
    card = await cardCommands(s).writeCard(text);
    expect(await Runner(s, fx, extractV3Schema).runNext(), RunResult.done);
    event = (await s.q('SELECT event_key FROM events WHERE card_id=?', [card])).single['event_key'] as String;
  });
  tearDown(() => db.close());
  tearDown(() => checkPeopleConversion(s)); // 第 5 步对拍；后注册的先执行，在关库之前

  Matcher rejected(String reason) => throwsA(isA<CommandRejected>().having((e) => e.reason, 'reason', reason));
  Future<String> logged(String kind) => s.tx(() => CommandJournal(s).record(kind, cardId: card, expectedRevision: 1, args: {'threadId': 't'}));
  // 旧命令写下的归属覆盖；[revokedBy] = 后来被这条命令作废；[migrated] = v13 升级时作废的（没有作废命令）
  Future<String> threadOverride(String origin, {String? revokedBy, bool migrated = false}) async {
    final id = s.newId();
    await s.x('INSERT INTO user_overrides (id, card_id, base_revision, target_kind, event_key, thread_id, operation, value_json, created_utc_ms, '
        "origin_command_id, revoked_utc_ms, revoked_by_command_id) VALUES (?, ?, 1, 'thread_link', ?, 't', 'set', ?, 5, ?, ?, ?)",
        [id, card, event, jsonEncode({'state': 'linked'}), origin, revokedBy == null && !migrated ? null : 6, revokedBy]);
    return id;
  }

  Future<String> rule(String origin, {String? revokedBy}) async {
    final id = s.newId();
    await s.x('INSERT INTO rejection_rules (id, kind, rule_key, rejected_utc_ms, origin_command_id, revoked_utc_ms, revoked_by_command_id) '
        "VALUES (?, 'thread_link', ?, 5, ?, ?, ?)", [id, 't|$event|$id', origin, revokedBy == null ? null : 6, revokedBy]);
    return id;
  }

  Future<List<Row>> threadRows() async => [
        ...await s.q("SELECT id, revoked_utc_ms, revoked_by_command_id FROM user_overrides WHERE target_kind='thread_link' ORDER BY id"),
        ...await s.q("SELECT id, revoked_utc_ms, revoked_by_command_id FROM rejection_rules ORDER BY id"),
      ];
  Future<String> summary() async => (await s.q('SELECT summary FROM events WHERE event_key=?', [event])).single['summary'] as String;

  test('纯事件线命令：全部种类都拒绝（retired），日志与覆盖零改动', () async {
    final ids = [for (final kind in retiredThreadCommands) await logged(kind)];
    await threadOverride(ids.first);
    final rows = await threadRows(), log = await s.q('SELECT * FROM command_log ORDER BY rowid');
    for (final id in ids) {
      await expectLater(UndoCommands(s).undo(id), rejected('retired'));
      await expectLater(UndoCommands(s).undo(id, includeLater: true), rejected('retired'));
    }
    expect([await threadRows(), await s.q('SELECT * FROM command_log ORDER BY rowid')], [rows, log]);
  });

  test('混合命令（旧 applyCardEdit）：摘要撤回原值，事件线的覆盖与规则原样不动；撤销后标记完成，不能再撤第二次', () async {
    final before = await summary();
    final command = await corrections.overrideSummary(card, event, '开题准备');
    await s.x("UPDATE command_log SET kind='applyCardEdit' WHERE id=?", [command]);
    await threadOverride(command); // 这条命令当时建的归属
    await threadOverride(command, migrated: true); // 同上，升级到 v13 时已作废
    await rule(command);
    final earlier = await logged('linkThread');
    await threadOverride(earlier, revokedBy: command); // 这条命令当时作废的旧归属与旧规则：不复活
    await rule(earlier, revokedBy: command);
    final rows = await threadRows();
    expect(await summary(), '开题准备');

    await UndoCommands(s).undo(command);
    expect([await summary(), await threadRows()], [before, rows]);
    expect((await s.q('SELECT undone_utc_ms FROM command_log WHERE id=?', [command])).single['undone_utc_ms'], isNotNull);
    await expectLater(UndoCommands(s).undo(command), rejected('stale'));
  });

  test('切段后同卡又有纯事件线命令：撤销切段不要求"含后续"，也不报 retired', () async {
    final split = await corrections.splitEvent(card, event, text.indexOf('找实习'));
    await threadOverride(await logged('linkThread'));
    expect(await s.q('SELECT 1 FROM events WHERE card_id=?', [card]), hasLength(2));
    await UndoCommands(s).undo(split);
    expect(await s.q('SELECT 1 FROM events WHERE card_id=?', [card]), hasLength(1));
  });
}
