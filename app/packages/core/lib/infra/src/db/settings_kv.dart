// settings 表的通用读写（2026-12-14）：值是 JSON 文本。各模块要存自己的小标记时用它，不直接写 settings 表。
import 'store.dart';

Future<String?> readSetting(Store s, String name) async =>
    (await s.q('SELECT value_json FROM settings WHERE name=?', [name])).firstOrNull?['value_json'] as String?;

/// 写（覆盖旧值）。在调用方的事务里。
Future<void> writeSetting(Store s, String name, String valueJson) => s.x(
      'INSERT INTO settings (name, value_json) VALUES (?, ?) ON CONFLICT(name) DO UPDATE SET value_json=excluded.value_json',
      [name, valueJson],
    );
