// 流水线、投影、命令共用的数据库入口：裸 SQL（与 06 的语句一一对应），事务一律走 Drift 的 transaction()。
import 'dart:async';

import 'package:drift/drift.dart';

import '../../../base/src/clock.dart';
import '../../../base/src/ids.dart';
import 'database.dart';

typedef Row = Map<String, Object?>;

/// 最外层事务提交前执行的钩子（architecture §2.5 第 4 条）：在同一事务里串行 await，抛错整笔回滚。
/// 嵌套事务（savepoint）不触发；钩子直接用 [AppDb] 写，不经过 Store，所以不会再次触发自己。
typedef BeforeCommit = Future<void> Function(AppDb db);

final _searchTransactionKey = Object();

class _SearchTransaction {
  _SearchTransaction(this.db);
  final AppDb db;
}

class Store {
  /// 由装配构造（assembly/assembly.dart 的 assembledStore），钩子按装配顺序执行。
  Store(this.db, this.clock, {IdGen? newId, List<BeforeCommit> beforeCommit = const []})
      : newId = newId ?? uuidV7,
        _beforeCommit = List.unmodifiable(beforeCommit);
  final AppDb db;
  final Clock clock;
  final IdGen newId;
  final List<BeforeCommit> _beforeCommit;
  int get now => clock.nowUtcMs();

  _SearchTransaction? get _searchTransaction {
    final value = Zone.current[_searchTransactionKey] as _SearchTransaction?;
    return value != null && identical(value.db, db) ? value : null;
  }

  List<Variable<Object>> _v(List<Object?> a) => [
    for (final x in a) Variable<Object>(x),
  ];

  Future<List<Row>> q(String sql, [List<Object?> args = const []]) async => [
    for (final r in await db.customSelect(sql, variables: _v(args)).get())
      r.data,
  ];

  /// 写语句；返回受影响的行数。
  Future<int> x(String sql, [List<Object?> args = const []]) async {
    // 单条公开写入也保证源数据与索引原子提交。命令中的写入并入外层事务。
    if (_searchTransaction == null) {
      return tx(() => x(sql, args));
    }
    final n = await db.customUpdate(sql, variables: _v(args));
    _notify();
    return n;
  }

  /// 通知界面的 watch 查询刷新。裸 SQL 不带"改了哪些表"的信息，所以一律标记全部表；事务里的通知由 Drift 攒到提交后发出。
  // lean: 界面同时活着的查询只有几个，全表标记的代价可以忽略；查询多到有感知时再按语句传表名。
  void _notify() => db.markTablesUpdated(db.allTables);

  /// 带 RETURNING 的写语句。
  Future<List<Row>> xr(String sql, [List<Object?> args = const []]) async {
    if (_searchTransaction == null) {
      return tx(() => xr(sql, args));
    }
    final rows = [
      for (final r in await db.customWriteReturning(sql, variables: _v(args)))
        r.data,
    ];
    _notify();
    return rows;
  }

  /// 当前是否在 [tx] 里（嵌套事务的提交由最外层决定）。
  bool get inTransaction => _searchTransaction != null;

  /// 一个事务。事务体里不做网络等待（m1-plan §2 第 2 条）。
  Future<T> tx<T>(Future<T> Function() body) {
    final parent = _searchTransaction;
    final current = _SearchTransaction(db);
    return db.transaction(
      () => runZoned(() async {
        final result = await body();
        if (parent == null) {
          for (final hook in _beforeCommit) {
            await hook(db);
          }
        }
        return result;
      }, zoneValues: {_searchTransactionKey: current}),
    );
  }
}
