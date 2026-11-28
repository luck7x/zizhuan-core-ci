// 时间块与分类的写入命令（docs/time-blocks-plan §2.3）：校验、revision、撤销凭据、清理。
// 不接入 command_log / undo.dart（那套服务识别结果的人工更正与人物、事件线命令）；撤销用这里返回的凭据，配合全局撤销条。
import 'package:characters/characters.dart';

import '../../../infra/src/db/store.dart';
import '../../../infra/src/commands/command_log.dart';

const _step = 300000; // 5 分钟
const _maxSpan = 86400000; // 24 小时
const _purgeAfter = 30 * 86400000;

/// 一次操作的撤销凭据：记下操作后每行的 revision 和改动前的字段。用过即作废。
class TimeUndo {
  TimeUndo._(this.kind, this.rows);
  final String kind; // block_create / block_update / block_delete / cat_create / cat_update / cat_move / cat_delete
  final List<({String table, String id, int revision, Map<String, Object?> before})> rows;
  bool _used = false;
}

class TimeCommands {
  TimeCommands(this.s);
  final Store s;

  Future<Row> _row(String table, String id) async {
    final r = await s.q('SELECT * FROM $table WHERE id=?', [id]);
    if (r.isEmpty) throw CommandRejected('not_found');
    if (r.single['deleted_utc_ms'] != null) throw CommandRejected('deleted');
    return r.single;
  }

  Future<bool> _liveCategory(String id) async =>
      (await s.q('SELECT 1 FROM time_categories WHERE id=? AND deleted_utc_ms IS NULL', [id])).isNotEmpty;

  /// 校验并规整块的字段；不合法抛 CommandRejected（原因见 App 的提示文字）。
  Future<Map<String, Object?>> _blockFields(String title, String? categoryId, int start, int end, String note) async {
    final t = title.trim(), n = note.trim();
    if (start % _step != 0 || end % _step != 0) throw CommandRejected('not_aligned');
    if (end <= start) throw CommandRejected('end_before_start');
    if (end - start > _maxSpan) throw CommandRejected('too_long');
    if (t.characters.length > 40) throw CommandRejected('title_too_long');
    if (n.characters.length > 500) throw CommandRejected('note_too_long');
    if (categoryId != null && !await _liveCategory(categoryId)) throw CommandRejected('category_missing');
    return {'title': t, 'category_id': categoryId, 'start_utc_ms': start, 'end_utc_ms': end, 'note': n};
  }

  Future<String> _name(String name, {String? except}) async {
    final n = name.trim();
    if (n.isEmpty) throw CommandRejected('name_empty');
    if (n.characters.length > 12) throw CommandRejected('name_too_long');
    final taken = await s.q('SELECT 1 FROM time_categories WHERE name=? AND deleted_utc_ms IS NULL AND id IS NOT ?', [n, except]);
    if (taken.isNotEmpty) throw CommandRejected('name_taken');
    return n;
  }

  int _color(int argb) {
    if (argb < 0xFF000000 || argb > 0xFFFFFFFF) throw CommandRejected('color_invalid');
    return argb;
  }

  Future<TimeUndo> _write(String kind, String table, String id, Map<String, Object?> after, Row old) async {
    final changed = {for (final e in after.entries) if (old[e.key] != e.value) e.key: e.value};
    final rev = (old['revision'] as int) + 1;
    await s.x('UPDATE $table SET ${[for (final k in changed.keys) '$k=?'].join(', ')}${changed.isEmpty ? '' : ', '}'
        'revision=?, updated_utc_ms=? WHERE id=?', [...changed.values, rev, s.now, id]);
    return TimeUndo._(kind, [(table: table, id: id, revision: rev, before: {for (final k in changed.keys) k: old[k]})]);
  }

  // ---------------------------------------------------------------- 时间块

  Future<(String, TimeUndo)> createBlock({required String title, String? categoryId, required int startUtcMs, required int endUtcMs,
          String note = '', required String tz}) =>
      s.tx(() async {
        final f = await _blockFields(title, categoryId, startUtcMs, endUtcMs, note), id = s.newId();
        await s.x(
          'INSERT INTO time_blocks (id, title, category_id, start_utc_ms, end_utc_ms, tz, note, created_utc_ms, updated_utc_ms) '
          'VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)',
          [id, f['title'], f['category_id'], f['start_utc_ms'], f['end_utc_ms'], tz, f['note'], s.now, s.now],
        );
        return (id, TimeUndo._('block_create', [(table: 'time_blocks', id: id, revision: 1, before: const <String, Object?>{})]));
      });

  /// 保存编辑面板；字段都没变时返回 null（不写库、不出撤销条）。
  Future<TimeUndo?> updateBlock(String id, {required String title, String? categoryId, required int startUtcMs, required int endUtcMs,
          String note = ''}) =>
      s.tx(() async {
        final old = await _row('time_blocks', id);
        final f = await _blockFields(title, categoryId, startUtcMs, endUtcMs, note);
        if (f.entries.every((e) => old[e.key] == e.value)) return null;
        return _write('block_update', 'time_blocks', id, f, old);
      });

  Future<TimeUndo> deleteBlock(String id) => s.tx(() async {
        final old = await _row('time_blocks', id);
        return _write('block_delete', 'time_blocks', id, {'deleted_utc_ms': s.now}, old);
      });

  // ---------------------------------------------------------------- 分类

  Future<(String, TimeUndo)> createCategory(String name, int argb) => s.tx(() async {
        final n = await _name(name), c = _color(argb), id = s.newId();
        final order = (await s.q('SELECT coalesce(max(sort_order), -1) + 1 AS o FROM time_categories')).single['o'] as int;
        await s.x(
          'INSERT INTO time_categories (id, name, color_argb, sort_order, created_utc_ms, updated_utc_ms) VALUES (?, ?, ?, ?, ?, ?)',
          [id, n, c, order, s.now, s.now],
        );
        return (id, TimeUndo._('cat_create', [(table: 'time_categories', id: id, revision: 1, before: const <String, Object?>{})]));
      });

  /// 改名或改色；都没变时返回 null。
  Future<TimeUndo?> updateCategory(String id, {String? name, int? argb}) => s.tx(() async {
        final old = await _row('time_categories', id);
        final after = {if (name != null) 'name': await _name(name, except: id), if (argb != null) 'color_argb': _color(argb)};
        if (after.entries.every((e) => old[e.key] == e.value)) return null;
        return _write('cat_update', 'time_categories', id, after, old);
      });

  /// 上移（delta = -1）或下移（+1）：与相邻的未删除分类交换顺序；已在头尾时返回 null。
  Future<TimeUndo?> moveCategory(String id, int delta) => s.tx(() async {
        final list = await s.q('SELECT * FROM time_categories WHERE deleted_utc_ms IS NULL ORDER BY sort_order, id');
        final i = list.indexWhere((r) => r['id'] == id), j = i + delta.sign;
        if (i < 0) throw CommandRejected('not_found');
        if (j < 0 || j >= list.length) return null;
        final a = list[i], b = list[j];
        final ua = await _write('cat_move', 'time_categories', id, {'sort_order': b['sort_order']}, a);
        final ub = await _write('cat_move', 'time_categories', b['id'] as String, {'sort_order': a['sort_order']}, b);
        return TimeUndo._('cat_move', [...ua.rows, ...ub.rows]);
      });

  /// 用到这个分类的未删除块数（删除前提示"N 个时间块会变成未分类"）。
  Future<int> blocksUsing(String categoryId) async =>
      (await s.q('SELECT count(*) AS n FROM time_blocks WHERE category_id=? AND deleted_utc_ms IS NULL', [categoryId])).single['n'] as int;

  /// 软删分类，并把它的未删除块改为未分类（同一事务）。
  Future<TimeUndo> deleteCategory(String id) => s.tx(() async {
        final old = await _row('time_categories', id);
        final cat = await _write('cat_delete', 'time_categories', id, {'deleted_utc_ms': s.now}, old);
        final rows = [...cat.rows];
        for (final b in await s.q('SELECT * FROM time_blocks WHERE category_id=? AND deleted_utc_ms IS NULL', [id])) {
          rows.addAll((await _write('cat_delete', 'time_blocks', b['id'] as String, {'category_id': null}, b)).rows);
        }
        return TimeUndo._('cat_delete', rows);
      });

  // ---------------------------------------------------------------- 撤销

  /// 撤销刚才那一步：先核对这些行之后没再改过（revision 仍等于操作后的值），否则 later_changes；凭据只能用一次。
  /// 删除分类的撤销：分类本身必须没再改过；它名下的块只恢复"仍是未分类且没再改过"的那些。
  Future<void> undo(TimeUndo u) => s.tx(() async {
        if (u._used) throw CommandRejected('already_undone');
        Future<Row?> now(String table, String id) async => (await s.q('SELECT * FROM $table WHERE id=?', [id])).firstOrNull;
        final head = u.rows.first, cur = await now(head.table, head.id);
        if (cur == null || cur['revision'] != head.revision) throw CommandRejected('later_changes');
        Future<void> put(String table, String id, int rev, Map<String, Object?> v) => s.x(
            'UPDATE $table SET ${[for (final k in v.keys) '$k=?'].join(', ')}, revision=?, updated_utc_ms=? WHERE id=?',
            [...v.values, rev + 1, s.now, id]);
        switch (u.kind) {
          case 'block_create' || 'cat_create':
            await put(head.table, head.id, head.revision, {'deleted_utc_ms': s.now});
          case 'block_update' || 'cat_update':
            if (head.before['name'] case final String n
                when (await s.q('SELECT 1 FROM time_categories WHERE name=? AND deleted_utc_ms IS NULL AND id<>?', [n, head.id])).isNotEmpty) {
              throw CommandRejected('later_changes');
            }
            final before = {...head.before};
            if (before['category_id'] case final String c when !await _liveCategory(c)) before['category_id'] = null; // 原来的分类已被删
            await put(head.table, head.id, head.revision, before);
          case 'cat_move':
            for (final r in u.rows) {
              final c = await now(r.table, r.id);
              if (c == null || c['revision'] != r.revision) throw CommandRejected('later_changes');
            }
            for (final r in u.rows) {
              await put(r.table, r.id, r.revision, r.before);
            }
          case 'block_delete':
            final cat = cur['category_id'] as String?;
            await put(head.table, head.id, head.revision,
                {'deleted_utc_ms': null, if (cat != null && !await _liveCategory(cat)) 'category_id': null});
          case 'cat_delete':
            if ((await s.q('SELECT 1 FROM time_categories WHERE name=? AND deleted_utc_ms IS NULL', [cur['name']])).isNotEmpty) {
              throw CommandRejected('later_changes');
            }
            await put(head.table, head.id, head.revision, {'deleted_utc_ms': null});
            for (final r in u.rows.skip(1)) {
              final b = await now(r.table, r.id);
              if (b != null && b['revision'] == r.revision && b['category_id'] == null && b['deleted_utc_ms'] == null) {
                await put(r.table, r.id, r.revision, r.before);
              }
            }
          default:
            throw StateError(u.kind);
        }
        u._used = true;
      });

  // ---------------------------------------------------------------- 清理

  /// 软删满 30 天的块与分类彻底删除（启动时与卡片回收站一起调）；分类外键 ON DELETE SET NULL 兜底已软删块的引用。
  Future<int> purgeExpired() => s.tx(() async {
        final cut = s.now - _purgeAfter;
        final a = await s.x('DELETE FROM time_blocks WHERE deleted_utc_ms IS NOT NULL AND deleted_utc_ms <= ?', [cut]);
        final b = await s.x('DELETE FROM time_categories WHERE deleted_utc_ms IS NOT NULL AND deleted_utc_ms <= ?', [cut]);
        return a + b;
      });
}
