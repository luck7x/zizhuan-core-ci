import 'package:uuid/uuid.dart';

/// 主键生成（02 §4.2：UUIDv7，按时间有序）。测试可换成确定性的实现。
typedef IdGen = String Function();

const _uuid = Uuid();
String uuidV7() => _uuid.v7();

/// 测试用：p1、p2…（[prefix] 区分种类）。
IdGen sequentialIds([String prefix = 'id']) {
  var n = 0;
  return () => '$prefix${++n}';
}
