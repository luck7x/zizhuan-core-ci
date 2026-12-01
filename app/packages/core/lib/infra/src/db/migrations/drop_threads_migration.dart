// v12 → v13（docs/milestones-plan.md §9）：删事件线的表之前，先去掉会读这些表的触发器，清残留，作废旧归属。
// 迁移专用、冻结。步骤顺序见 database.dart 的 from12To13；升级链整体是一个事务。
import 'package:drift/drift.dart';

/// 删表顺序：先子表，最后 threads。归属结果已在 v12 迁进 card_event_links。
const threadTables = [
  'thread_event_links', 'thread_aliases', 'thread_status_history', 'thread_suggestions', 'thread_resolution_outputs', 'threads',
];

Future<void> beforeDropThreads(GeneratedDatabase db, {required int nowUtcMs}) async {
  // 卡片、事件上的搜索触发器会读 thread_event_links：全部先删，删完表再按新定义建回来
  for (final r in await db.customSelect("SELECT name FROM sqlite_master WHERE type='trigger' AND name GLOB 'search_dirty_*'").get()) {
    await db.customStatement('DROP TRIGGER "${r.data['name']}"');
  }
  await db.customStatement("DELETE FROM search_index WHERE kind='thread'");
  await db.customStatement("DELETE FROM search_dirty WHERE kind='thread'");
  // 归属的人工决定已经在 card_event_links 里；旧行只作历史
  await db.customStatement(
      "UPDATE user_overrides SET revoked_utc_ms=? WHERE target_kind='thread_link' AND revoked_utc_ms IS NULL", [nowUtcMs]);
}
