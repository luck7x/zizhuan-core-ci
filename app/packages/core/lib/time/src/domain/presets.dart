// 时间块的预设分类（docs/time-blocks-plan §3.1）：建库/升级时写入一次。
// 颜色（2026-12-07 用户定，原来的太跳）：一组柔和的"灰调"色——以用户认可的排版原型里的五色（鼠尾草绿、灰蓝、灰玫瑰、芥末黄、陶土橙）为准，
// 其余三色在同一明度（OKLCH L≈0.63）与饱和度（C≈0.09–0.11）下补在色相空档里。正常视觉两两 OKLab 距离 ≥ 0.069；
// 这种柔和色在红绿色弱下有几对难分（原型的五色本身也是），块上的标签写着名字，可以区分。
class TimeCategoryPreset {
  const TimeCategoryPreset(this.key, this.name, this.argb);
  final String key, name;
  final int argb;
}

const timeCategoryPresets = [
  TimeCategoryPreset('work', '工作', 0xFF4F7FC0), // 灰蓝
  TimeCategoryPreset('study', '学习', 0xFF4E9A7C), // 鼠尾草绿
  TimeCategoryPreset('sport', '运动', 0xFF7C964C), // 橄榄绿
  TimeCategoryPreset('rest', '休息', 0xFFC99A2E), // 芥末黄
  TimeCategoryPreset('social', '社交', 0xFFC2607F), // 灰玫瑰
  TimeCategoryPreset('commute', '通勤', 0xFF4398A9), // 灰青
  TimeCategoryPreset('fun', '娱乐', 0xFF997ABE), // 灰紫
  TimeCategoryPreset('chores', '杂事', 0xFFD9824A), // 陶土橙
  // 2026-12-10 用户要的：睡觉不受计时 3 小时、不跨天的限制（commands/timer.dart）。夜蓝，比其它几色暗一档；和灰蓝的距离 0.069，与上面最近的一对相当
  TimeCategoryPreset('sleep', '睡觉', 0xFF5D6A9E),
];

/// 换色之前的预设颜色（v5–2026-12-07）：已装的 App 里，预设分类还是这个颜色（用户没改过）的，开库时换成新色（refreshPresetColors）。
const presetColorsV1 = {
  'work': 0xFF0F83DE, 'study': 0xFF4ADD8C, 'sport': 0xFFE0576A, 'rest': 0xFFB79FFD,
  'social': 0xFF973D9D, 'commute': 0xFF09AEAE, 'fun': 0xFFE19005, 'chores': 0xFF797A08,
};

/// 未分类的块用的颜色（不是表里的行）。
const uncategorizedArgb = 0xFF8A8F98;
