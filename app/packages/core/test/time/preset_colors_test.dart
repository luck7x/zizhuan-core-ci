// 预设换色（2026-12-07）：新装是新色；已装的 App 里还是旧颜色的预设分类开库时换成新色，用户改过颜色的不动；再调用不再改。
import 'package:drift/native.dart';
import 'package:test/test.dart';
import 'package:zizhuan_core/assembly/assembly.dart';
import 'package:zizhuan_core/base/src/clock.dart';
import 'package:zizhuan_core/time/src/commands/preset_colors.dart';
import 'package:zizhuan_core/time/src/domain/presets.dart';

void main() {
  test('还是旧颜色的预设换成新色，改过的不动；幂等', () async {
    final db = assembledDb(NativeDatabase.memory());
    final s = assembledStore(db, FakeClock(1000));
    Future<Map<String, int>> colors() async =>
        {for (final r in await s.q('SELECT preset_key, color_argb FROM time_categories WHERE preset_key IS NOT NULL')) r['preset_key'] as String: r['color_argb'] as int};
    expect(await colors(), {for (final p in timeCategoryPresets) p.key: p.argb}); // 新装就是新色
    await s.x("UPDATE time_categories SET color_argb=? WHERE preset_key='work'", [presetColorsV1['work']]); // 模拟旧版装的
    await s.x("UPDATE time_categories SET color_argb=? WHERE preset_key='study'", [presetColorsV1['study']]);
    await s.x("UPDATE time_categories SET color_argb=4278255360 WHERE preset_key='fun'"); // 用户改过：0xFF00FF00
    expect(await refreshPresetColors(s), 2);
    final now = await colors();
    expect([now['work'], now['study'], now['fun']], [0xFF4F7FC0, 0xFF4E9A7C, 0xFF00FF00]);
    expect(await refreshPresetColors(s), 0);
    await db.close();
  });
}
