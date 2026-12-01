// v12 里事件线的表（v13 已删）：只给冻结转换器的测试用，按 v12 的表定义建，不含搜索触发器。
import 'package:drift/drift.dart';

Future<void> createLegacyThreadTables(GeneratedDatabase db) async {
  for (final sql in const [
    'CREATE TABLE threads (id TEXT PRIMARY KEY, title TEXT NOT NULL, summary TEXT, '
        "status TEXT NOT NULL CHECK (status IN ('active','no_followup','paused','ended')), started_utc_ms INTEGER, "
        'remind_exempt INTEGER NOT NULL DEFAULT 0 CHECK (remind_exempt IN (0,1)), created_utc_ms INTEGER NOT NULL, archived_utc_ms INTEGER)',
    'CREATE TABLE thread_aliases (id TEXT PRIMARY KEY, thread_id TEXT NOT NULL REFERENCES threads(id), alias TEXT NOT NULL, '
        'alias_norm TEXT NOT NULL, created_utc_ms INTEGER NOT NULL)',
    'CREATE TABLE thread_status_history (id TEXT PRIMARY KEY, thread_id TEXT NOT NULL REFERENCES threads(id), '
        "status TEXT NOT NULL CHECK (status IN ('active','no_followup','paused','ended')), effective_utc_ms INTEGER NOT NULL, "
        "recorded_utc_ms INTEGER NOT NULL, source TEXT NOT NULL CHECK (source IN ('diary_explicit','user','system')), "
        "reason TEXT CHECK (reason IN ('start','stale','resume','correction','manual','checkin')), "
        'evidence_event_key TEXT REFERENCES event_identities(event_key) ON DELETE SET NULL, note TEXT)',
    'CREATE TABLE thread_event_links (id TEXT PRIMARY KEY, thread_id TEXT NOT NULL REFERENCES threads(id), '
        'event_key TEXT NOT NULL REFERENCES events(event_key) ON DELETE CASCADE, '
        "state TEXT NOT NULL CHECK (state IN ('linked','possible','rejected')), via TEXT NOT NULL CHECK (via IN ('manual','alias','decision')), "
        'model_choice_p REAL, model_confidence REAL, '
        "kind_raw TEXT CHECK (kind_raw IN ('progress','mention','status_change','unrelated')), kind_p REAL, kind_confidence REAL, "
        "kind_effective TEXT NOT NULL DEFAULT 'mention' CHECK (kind_effective IN ('progress','mention')), "
        'is_key INTEGER NOT NULL DEFAULT 0 CHECK (is_key IN (0,1)), user_verified INTEGER NOT NULL DEFAULT 0 CHECK (user_verified IN (0,1)), '
        'UNIQUE (thread_id, event_key))',
    "CREATE UNIQUE INDEX one_linked_thread ON thread_event_links(event_key) WHERE state = 'linked'",
    'CREATE TABLE thread_resolution_outputs (id TEXT PRIMARY KEY, card_id TEXT NOT NULL REFERENCES cards(id) ON DELETE CASCADE, '
        'source_run_id TEXT NOT NULL REFERENCES analysis_runs(id) ON DELETE CASCADE, context_hash TEXT NOT NULL, '
        'payload_json TEXT NOT NULL, created_utc_ms INTEGER NOT NULL)',
  ]) {
    await db.customStatement(sql);
  }
}
