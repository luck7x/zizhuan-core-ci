// v14（逐卡识别）的旧库：直接写当时的行，供冻结的转换器和真实升级测试使用。
// 只依赖冻结的 schema，不依赖当前的表，以后删旧表也不受影响。全部虚构。
import 'dart:convert';

import 'package:drift/drift.dart';
import 'package:drift/native.dart';
import 'package:sqlite3/sqlite3.dart';
import 'package:zizhuan_core/assembly/assembly.dart';
import 'package:zizhuan_core/base/src/clock.dart';
import 'package:zizhuan_core/base/src/logical_day.dart';
import 'package:zizhuan_core/infra/src/db/database.dart';
import 'package:zizhuan_core/infra/src/db/store.dart';

import '../drift/app_db/generated/schema_v14.dart' show DatabaseAtV14;

/// 停在 v14 的库：能用 [Store]，但不升级。要升级时关掉它，用 [LegacyDb.upgrade] 重新打开同一个库。
class _FrozenDb extends AppDb {
  _FrozenDb(super.e);
  @override
  int get schemaVersion => 14;
  @override
  MigrationStrategy get migration => MigrationStrategy(beforeOpen: (_) => customStatement('PRAGMA foreign_keys = ON'));
}

class LegacyDb {
  LegacyDb._(this._raw, this.clock);
  final Database _raw;
  final Clock clock;
  late final AppDb db = _FrozenDb(NativeDatabase.opened(_raw, closeUnderlyingOnClose: false));

  static Future<LegacyDb> open(Clock clock) async {
    final raw = sqlite3.openInMemory();
    final empty = DatabaseAtV14(NativeDatabase.opened(raw, closeUnderlyingOnClose: false));
    await empty.customSelect('SELECT 1').get(); // 打开时建好全部 v14 的表
    await empty.close();
    return LegacyDb._(raw, clock);
  }

  /// 关掉 v14 的库，按正式的升级链升到当前版本。
  Future<AppDb> upgrade() async {
    await db.close();
    return assembledDb(NativeDatabase.opened(_raw, closeUnderlyingOnClose: false), clock: clock);
  }

  void dispose() => _raw.close();
}

/// 一张卡：每段一句，每段都提到"小张"；给了 [text] 时是只有这一段、没有人物的卡。[recognized] 为 false 时只有卡片，没识别过。
/// [daysAgo] = 记录时间往前几天。返回卡片 id。
Future<String> writeLegacyCard(Store s, {String? text, int segments = 1, int daysAgo = 0, bool recognized = true, String state = 'done'}) => s.tx(() async {
      final card = s.newId(), run = s.newId(), at = s.now - daysAgo * Duration.millisecondsPerDay;
      final texts = text != null ? [text] : [for (var i = 0; i < segments; i++) '小张来了$i次。'], content = texts.join();
      final date = logicalDate(utcMsToWall('Asia/Shanghai', at), 240).toIso8601String().substring(0, 10);
      await s.x(
          'INSERT INTO cards (id, content, input_utc_ms, input_tz, input_offset_min, record_date, day_boundary_min, current_run_id, '
          "projection_revision, analysis_state, created_utc_ms, updated_utc_ms) VALUES (?, ?, ?, 'Asia/Shanghai', 480, ?, 240, ?, ?, ?, ?, ?)",
          [card, content, at, date, recognized ? run : null, recognized ? 1 : null, state, at, at]);
      if (!recognized) return card;
      await s.x(
          'INSERT INTO analysis_runs (id, card_id, card_revision, generation, config_hash, content_sha256, outcome, stages_json, started_utc_ms) '
          "VALUES (?, ?, 1, 1, 'c', 'h', 'done', '{}', ?)",
          [run, card, at]);
      final outputs = {
        'extract': {
          'segments': [for (final t in texts) {'text': t}],
          'people': [if (text == null) {'ref': 'p', 'surface': '小张', 'descriptor': ''}],
          'events': [
            for (var i = 0; i < texts.length; i++)
              {'segment': i, 'mentions': [if (text == null) {'person': 'p', 'role': 'mentioned', 'spans': [[0, 2]]}]},
          ],
          'milestones': <Object>[],
          'relations': <Object>[],
        },
        'time': {'events': [for (var i = 0; i < texts.length; i++) {'segment': i, 'mentions': <Object>[]}]},
      };
      for (final MapEntry(key: stage, value: payload) in outputs.entries) {
        await s.x('INSERT INTO run_outputs (run_id, stage, payload_json) VALUES (?, ?, ?)', [run, stage, jsonEncode(payload)]);
      }
      var start = 0;
      for (final (i, t) in texts.indexed) {
        final key = s.newId(), end = start + t.length;
        await s.x(
            'INSERT INTO event_identities (event_key, card_id, anchor_revision, anchor_start, anchor_end, anchor_text, anchor_before, anchor_after, '
            "state, created_utc_ms) VALUES (?, ?, 1, ?, ?, ?, '', '', 'active', ?)",
            [key, card, start, end, t, at]);
        await s.x(
            'INSERT INTO events (event_key, card_id, source_revision, source_run_id, ordinal, span_start, span_end, tense, occurs_precision, '
            "occurs_status, occurs_source, sort_utc_ms) VALUES (?, ?, 1, ?, ?, ?, ?, 'past', 'unknown', 'none', 'default_input', ?)",
            [key, card, run, i, start, end, at]);
        start = end;
      }
      return card;
    });
