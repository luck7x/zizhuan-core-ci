// 预设分类换色（2026-12-07 用户定：原来的颜色太跳，换成一组柔和色，见 domain/presets.dart）：已装的 App 开库时，
// 预设分类还是旧颜色的（用户没改过）换成新色；改过颜色的不动。条件本身就是幂等的，每次开库调用都安全。
import '../../../infra/src/db/store.dart';
import '../domain/presets.dart';

/// 返回换了几个。
Future<int> refreshPresetColors(Store s) => s.tx(() async {
      var n = 0;
      for (final p in timeCategoryPresets) {
        final old = presetColorsV1[p.key];
        if (old == null || old == p.argb) continue;
        n += await s.x('UPDATE time_categories SET color_argb=?, revision=revision+1, updated_utc_ms=? WHERE preset_key=? AND color_argb=?',
            [p.argb, s.now, p.key, old]);
      }
      return n;
    });

/// 已装的 App 补上"睡觉"预设（2026-12-10）：只补一次（settings 里记一笔），用户删掉后不复活；已经有叫"睡觉"的分类就把它当成这个预设。
Future<bool> addSleepPreset(Store s) => s.tx(() async {
      if ((await s.q("SELECT 1 FROM settings WHERE name='preset_sleep_added'")).isNotEmpty) return false;
      await s.x("INSERT INTO settings (name, value_json) VALUES ('preset_sleep_added', 'true')");
      if ((await s.q("SELECT 1 FROM time_categories WHERE preset_key='sleep'")).isNotEmpty) return false; // 新装时已建
      final p = timeCategoryPresets.firstWhere((p) => p.key == 'sleep');
      if ((await s.x("UPDATE time_categories SET preset_key='sleep' WHERE name=? AND deleted_utc_ms IS NULL", [p.name])) > 0) return false;
      final order = (await s.q('SELECT coalesce(max(sort_order), -1) + 1 AS o FROM time_categories')).single['o'] as int;
      await s.x('INSERT INTO time_categories (id, name, color_argb, sort_order, preset_key, created_utc_ms, updated_utc_ms) VALUES (?, ?, ?, ?, ?, ?, ?)',
          ['tc-${p.key}', p.name, p.argb, order, p.key, s.now, s.now]);
      return true;
    });
