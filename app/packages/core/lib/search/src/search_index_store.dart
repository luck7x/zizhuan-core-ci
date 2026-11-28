// 触发器记录脏文档；只读取、切分与写入这些文档，普通开库不扫描全库。
import 'dart:convert';

import 'package:drift/drift.dart';

import 'tokenizer.dart';

const searchKinds = {'card', 'event', 'thread', 'person'};
const searchIndexVersion = 'bigrams_nfkc_v1';
const searchIndexVersionSetting = 'search_index_version';

String _docKey(String kind, String id) =>
    'doc${utf8.encode('$kind|$id').map((v) => v.toRadixString(16).padLeft(2, '0')).join()}';

typedef _Document = ({String title, String body});

Future<List<Map<String, Object?>>> _query(
  GeneratedDatabase db,
  String sql, [
  List<Object?> args = const [],
]) async => [
  for (final row
      in await db
          .customSelect(
            sql,
            variables: [for (final arg in args) Variable<Object>(arg)],
          )
          .get())
    row.data,
];

Future<_Document?> _document(
  GeneratedDatabase db,
  String kind,
  String id,
) async {
  switch (kind) {
    case 'card':
      final rows = await _query(
        db,
        'SELECT content FROM cards WHERE id=? AND deleted_utc_ms IS NULL',
        [id],
      );
      return rows.isEmpty
          ? null
          : (title: '', body: rows.single['content'] as String);
    case 'event':
      final rows = await _query(
        db,
        'SELECT e.summary FROM events e JOIN cards c ON c.id=e.card_id '
        'JOIN event_identities i ON i.event_key=e.event_key '
        "WHERE e.event_key=? AND i.state='active' AND c.deleted_utc_ms IS NULL "
        'AND e.source_revision=c.revision AND e.source_run_id=c.current_run_id',
        [id],
      );
      return rows.isEmpty
          ? null
          : (title: rows.single['summary'] as String? ?? '', body: '');
    case 'person':
      final rows = await _query(
        db,
        'SELECT display_name FROM people WHERE id=? AND is_self=0 AND archived_utc_ms IS NULL AND merged_into IS NULL',
        [id],
      );
      if (rows.isEmpty) return null;
      final aliases = await _query(
        db,
        'SELECT alias FROM person_aliases WHERE person_id=? AND revoked_utc_ms IS NULL ORDER BY created_utc_ms,id',
        [id],
      );
      return (
        title: rows.single['display_name'] as String,
        body: aliases.map((r) => r['alias'] as String).join('\n'),
      );
    case 'thread':
      final rows = await _query(
        db,
        'SELECT title FROM threads WHERE id=? AND archived_utc_ms IS NULL',
        [id],
      );
      if (rows.isEmpty) return null;
      final aliases = await _query(
        db,
        'SELECT alias FROM thread_aliases WHERE thread_id=? ORDER BY created_utc_ms,id',
        [id],
      );
      final summaries = await _query(
        db,
        'SELECT e.summary FROM thread_event_links l JOIN events e ON e.event_key=l.event_key '
        'JOIN cards c ON c.id=e.card_id JOIN event_identities i ON i.event_key=e.event_key '
        "WHERE l.thread_id=? AND l.state='linked' AND i.state='active' AND c.deleted_utc_ms IS NULL "
        'AND e.source_revision=c.revision AND e.source_run_id=c.current_run_id '
        'ORDER BY c.input_utc_ms DESC,c.id DESC,e.ordinal DESC,e.event_key LIMIT 20',
        [id],
      );
      return (
        title: rows.single['title'] as String,
        body: [
          ...aliases.map((r) => r['alias'] as String),
          ...summaries.map((r) => r['summary'] as String? ?? ''),
        ].join('\n'),
      );
    default:
      throw ArgumentError.value(kind, 'kind');
  }
}

Future<void> _write(
  GeneratedDatabase db,
  String table,
  String sql,
  List<Object?> args,
) async {
  await db.customUpdate(
    sql,
    variables: [for (final arg in args) Variable<Object>(arg)],
    updates: db.allTables.where((t) => t.actualTableName == table).toSet(),
  );
}

/// 调用方保证事务。触发器的队列也是事务数据，savepoint 失败会一起回滚。
Future<void> refreshSearchIndex(GeneratedDatabase db) async {
  final dirty = await _query(
    db,
    'SELECT kind,owner_id FROM search_dirty ORDER BY kind,owner_id',
  );
  for (final row in dirty) {
    final kind = row['kind'] as String, id = row['owner_id'] as String;
    final doc = await _document(db, kind, id);
    final key = _docKey(kind, id);
    final existing = await _query(
      db,
      'SELECT rowid,title_raw,body_raw FROM search_index WHERE search_index MATCH ?',
      ['doc_key : "$key"'],
    );
    final title = doc == null ? null : normalizeSearchText(doc.title);
    final body = doc == null ? null : normalizeSearchText(doc.body);
    if (existing.length != (doc == null ? 0 : 1) ||
        (doc != null &&
            (existing.single['title_raw'] != title ||
                existing.single['body_raw'] != body))) {
      for (final old in existing) {
        await _write(
          db,
          'search_index',
          'DELETE FROM search_index WHERE rowid=?',
          [old['rowid']],
        );
      }
      if (doc != null) {
        await _write(
          db,
          'search_index',
          'INSERT INTO search_index(kind,owner_id,title,body,title_raw,body_raw,doc_key) VALUES (?,?,?,?,?,?,?)',
          [
            kind,
            id,
            searchTokens(doc.title).join(' '),
            searchTokens(doc.body).join(' '),
            title,
            body,
            key,
          ],
        );
      }
    }
    await _write(
      db,
      'search_dirty',
      'DELETE FROM search_dirty WHERE kind=? AND owner_id=?',
      [kind, id],
    );
  }
}

/// 只在旧 schema 升级、切分规则版本变化或显式修复时全量重建。
Future<void> rebuildSearchIndex(GeneratedDatabase db) async {
  await _write(db, 'search_index', 'DELETE FROM search_index', []);
  await _write(db, 'search_dirty', 'DELETE FROM search_dirty', []);
  for (final (kind, table, key) in [
    ('card', 'cards', 'id'),
    ('event', 'events', 'event_key'),
    ('thread', 'threads', 'id'),
    ('person', 'people', 'id'),
  ]) {
    await _write(
      db,
      'search_dirty',
      'INSERT OR IGNORE INTO search_dirty(kind,owner_id) SELECT ?, $key FROM $table',
      [kind],
    );
  }
  await refreshSearchIndex(db);
  await _write(
    db,
    'settings',
    'INSERT OR REPLACE INTO settings(name,value_json) VALUES (?,?)',
    [searchIndexVersionSetting, '"$searchIndexVersion"'],
  );
}

/// 同版本备份保留原子快照中的索引与脏队列，不强制全量重建。
/// 直接 SQL 未经过 Store 的写入只需补处理持久化脏队列。
Future<void> ensureSearchIndex(
  GeneratedDatabase db, {
  bool forceRebuild = false,
}) async {
  final version = await _query(
    db,
    'SELECT value_json FROM settings WHERE name=?',
    [searchIndexVersionSetting],
  );
  if (forceRebuild ||
      version.isEmpty ||
      version.single['value_json'] != '"$searchIndexVersion"') {
    await rebuildSearchIndex(db);
  } else {
    await refreshSearchIndex(db);
  }
}
