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
