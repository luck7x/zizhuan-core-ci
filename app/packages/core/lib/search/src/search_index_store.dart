// 触发器记录脏文档；只读取、切分与写入这些文档，普通开库不扫描全库。
import 'dart:convert';

import 'package:drift/drift.dart';

import '../../infra/src/db/store.dart';
import 'tokenizer.dart';

const searchKinds = {'card', 'person'}; // 大事不进索引，按名字和说明直接查表；事件文档 v15 起没有了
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
  String id, {
  bool images = true,
}) async {
  switch (kind) {
    case 'card':
      final rows = await _query(
        db,
        'SELECT * FROM cards WHERE id=? AND deleted_utc_ms IS NULL',
        [id],
      );
      if (rows.isEmpty) return null;
      // 图片说明与图中文字并进卡片正文（card-images-plan §4）；没有说明的卡片正文与以前一样。v19 之前的库（升级途中）没有图片表
      final notes = !images ? const <Map<String, Object?>>[] : await _query(
        db,
        'SELECT DISTINCT ic.caption, ic.visible_text FROM cards c JOIN card_images ci ON ci.card_id=c.id AND ci.revision=c.revision '
        'JOIN image_captions ic ON ic.image_sha256=ci.image_sha256 AND ic.unsupported=0 WHERE c.id=? ORDER BY ci.ordinal, ic.created_utc_ms',
        [id],
      );
      return (
        title: '',
        body: [
          rows.single['content'] as String,
          for (final n in notes) ...[n['caption'] as String, n['visible_text'] as String],
          rows.single['heard'] as String? ?? '', // 名字校对过的卡：语音写成的样子也搜得到（v26 之前的库没有这一列）
        ].where((t) => t.isNotEmpty).join('\n'),
      );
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
    case 'event' || 'thread': // 已退役：万一还有残留的脏项，只清掉索引。抛错会让之后每一次提交都失败
      return null;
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

/// 这些卡片要重新进索引（图片说明写好时；卡片本身的变化由触发器登记）。在调用方的事务里，提交前刷新。
Future<void> markCardsForSearch(Store s, Iterable<String> ids) async {
  for (final id in ids) {
    await s.x("INSERT OR IGNORE INTO search_dirty(kind, owner_id) VALUES ('card', ?)", [id]);
  }
}

/// 调用方保证事务。触发器的队列也是事务数据，savepoint 失败会一起回滚。
Future<void> refreshSearchIndex(GeneratedDatabase db) async {
  final dirty = await _query(
    db,
    'SELECT kind,owner_id FROM search_dirty ORDER BY kind,owner_id',
  );
  final images = dirty.isNotEmpty &&
      (await _query(db, "SELECT 1 FROM sqlite_schema WHERE type='table' AND name='image_captions'")).isNotEmpty;
  for (final row in dirty) {
    final kind = row['kind'] as String, id = row['owner_id'] as String;
    final doc = await _document(db, kind, id, images: images);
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
