// time 模块的撤销回执（docs/milestones-plan.md §4.3）：只管机制——每行按键（可以是复合主键）记下操作后的 revision 与改动前的字段；
// 撤销时按键读当前行、核 revision、写回。整个撤销一个事务，事务提交后才标"已用"（失败整笔回滚、回执仍可再用）。
// 哪些行必须核对、哪些可以跳过，由各命令自己的撤销策略决定。不进 command_log / undo.dart。
import '../../../infra/src/commands/command_log.dart';
import '../../../infra/src/db/store.dart';

typedef ReceiptRow = ({String table, Map<String, Object?> key, int revision, Map<String, Object?> before});

/// 一次操作的撤销凭据（时间块、分类、大事共用）。用过即作废。
class TimeUndo {
  TimeUndo(this.kind, this.rows);
  final String kind; // block_* / cat_* / event_*
  final List<ReceiptRow> rows;
  bool _used = false;
}

String _where(Map<String, Object?> key) => [for (final k in key.keys) '$k=?'].join(' AND ');

/// 这一行现在的样子；不存在为 null。
Future<Row?> currentRow(Store s, ReceiptRow r) async =>
    (await s.q('SELECT * FROM ${r.table} WHERE ${_where(r.key)}', r.key.values.toList())).firstOrNull;

/// 这一行自回执以后没再改过（还在，revision 仍是操作后的值）。
Future<bool> unchangedSince(Store s, ReceiptRow r) async => (await currentRow(s, r))?['revision'] == r.revision;

/// 撤销时写回字段：revision = 回执里的 revision + 1。
Future<void> putRow(Store s, ReceiptRow r, Map<String, Object?> values) => s.x(
    'UPDATE ${r.table} SET ${[for (final k in values.keys) '$k=?', 'revision=?', 'updated_utc_ms=?'].join(', ')} WHERE ${_where(r.key)}',
    [...values.values, r.revision + 1, s.now, ...r.key.values]);

/// 改一行：只写变了的字段，revision + 1；返回这一行的回执。
Future<ReceiptRow> writeRow(Store s, String table, Map<String, Object?> key, Map<String, Object?> after, Row old) async {
  final changed = {for (final e in after.entries) if (old[e.key] != e.value) e.key: e.value};
  final rev = (old['revision'] as int) + 1;
  await s.x('UPDATE $table SET ${[for (final k in changed.keys) '$k=?', 'revision=?', 'updated_utc_ms=?'].join(', ')} WHERE ${_where(key)}',
      [...changed.values, rev, s.now, ...key.values]);
  return (table: table, key: key, revision: rev, before: {for (final k in changed.keys) k: old[k]});
}

/// 新插入的一行（revision 1，改动前为空）。
ReceiptRow insertedRow(String table, Map<String, Object?> key) => (table: table, key: key, revision: 1, before: const {});

/// 执行撤销：[body] 在事务里跑，事务提交后才标已用。只能在最外层调用——嵌在别的事务里时外层可能回滚，"已用"就不可信。
Future<void> runUndo(Store s, TimeUndo u, Future<void> Function() body) async {
  if (u._used) throw CommandRejected('already_undone');
  if (s.inTransaction) throw StateError('时间模块的撤销只能在最外层执行');
  await s.tx(body);
  u._used = true;
}
