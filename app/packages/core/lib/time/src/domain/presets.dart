// 时间块的预设分类（docs/time-blocks-plan §3.1）：建库/升级时写入一次。
// 颜色按 OKLCH 色相大致等间隔、亮度交错挑选：正常视觉两两最小 OKLab 距离 0.159，红绿色弱模拟后 ≥ 0.099。
class TimeCategoryPreset {
  const TimeCategoryPreset(this.key, this.name, this.argb);
  final String key, name;
  final int argb;
}

const timeCategoryPresets = [
  TimeCategoryPreset('work', '工作', 0xFF0F83DE),
  TimeCategoryPreset('study', '学习', 0xFF4ADD8C),
  TimeCategoryPreset('sport', '运动', 0xFFE0576A),
  TimeCategoryPreset('rest', '休息', 0xFFB79FFD),
  TimeCategoryPreset('social', '社交', 0xFF973D9D),
  TimeCategoryPreset('commute', '通勤', 0xFF09AEAE),
  TimeCategoryPreset('fun', '娱乐', 0xFFE19005),
  TimeCategoryPreset('chores', '杂事', 0xFF797A08),
];

/// 未分类的块用的颜色（不是表里的行）。
const uncategorizedArgb = 0xFF8A8F98;
