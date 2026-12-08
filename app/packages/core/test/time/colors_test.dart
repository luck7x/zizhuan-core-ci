// OKLab 色差、候选配色与色值解析测试（方案 §3.2、§8）。
import 'dart:math' as math;

import 'package:test/test.dart';
import 'package:zizhuan_core/time/src/domain/colors.dart';
import 'package:zizhuan_core/time/src/domain/presets.dart';

int _candidateArgb(double lightness, double chroma, int hue) {
  final angle = hue * math.pi / 180;
  final a = chroma * math.cos(angle), b = chroma * math.sin(angle);
  final l = math.pow(lightness + 0.3963377774 * a + 0.2158037573 * b, 3).toDouble();
  final m = math.pow(lightness - 0.1055613458 * a - 0.0638541728 * b, 3).toDouble();
  final s = math.pow(lightness - 0.0894841775 * a - 1.2914855480 * b, 3).toDouble();
  final rgb = [
    4.0767416621 * l - 3.3077115913 * m + 0.2309699292 * s,
    -1.2684380046 * l + 2.6097574011 * m - 0.3413193965 * s,
    -0.0041960863 * l - 0.7034186147 * m + 1.7076147010 * s,
  ];
  int channel(double value) {
    final srgb = value <= 0.0031308 ? value * 12.92 : 1.055 * math.pow(value, 1 / 2.4) - 0.055;
    return (srgb.clamp(0.0, 1.0) * 255).round();
  }

  return 0xFF000000 | (channel(rgb[0]) << 16) | (channel(rgb[1]) << 8) | channel(rgb[2]);
}

List<int> _candidateColors() {
  final result = <int>[];
  for (var hue = 0; hue < 360; hue += 5) {
    for (var step = 0; step <= 7; step++) {
      final lightness = 0.52 + 0.04 * step;
      for (var c = 0; c <= 34; c++) {
        final chroma = 0.17 - c * 0.005;
        final angle = hue * math.pi / 180;
        final a = chroma * math.cos(angle), b = chroma * math.sin(angle);
        final l = math.pow(lightness + 0.3963377774 * a + 0.2158037573 * b, 3).toDouble();
        final m = math.pow(lightness - 0.1055613458 * a - 0.0638541728 * b, 3).toDouble();
        final s = math.pow(lightness - 0.0894841775 * a - 1.2914855480 * b, 3).toDouble();
        final rgb = [
          4.0767416621 * l - 3.3077115913 * m + 0.2309699292 * s,
          -1.2684380046 * l + 2.6097574011 * m - 0.3413193965 * s,
          -0.0041960863 * l - 0.7034186147 * m + 1.7076147010 * s,
        ];
        if (rgb.every((v) => v >= 0 && v <= 1) || c == 34) {
          result.add(_candidateArgb(lightness, chroma, hue));
          break;
        }
      }
    }
  }
  return result;
}

void main() {
  final presetColors = timeCategoryPresets.map((preset) => preset.argb).toList();

  test('预设在正常视觉下保持区分（2026-12-07 换成柔和色：以好看为先，红绿色弱下有几对难分，标签写着名字）', () {
    for (var i = 0; i < presetColors.length; i++) {
      for (var j = i + 1; j < presetColors.length; j++) {
        expect(deltaE(presetColors[i], presetColors[j]), greaterThanOrEqualTo(0.065), reason: '${hexOf(presetColors[i])} ${hexOf(presetColors[j])}');
        expect(closestName(presetColors[i], {'x': presetColors[j]}), isNull); // 预设之间改色时不互相提示"很接近"
      }
    }
  });

  test('自动配色确定且取候选集中最远的一色', () {
    final existing = [presetColors[0], presetColors[1], presetColors[2]];
    final chosen = autoColor(existing);
    expect(autoColor(existing), chosen);
    double nearest(int candidate) => existing.map((color) => colorDistance(candidate, color)).reduce(math.min);
    final chosenDistance = nearest(chosen);
    for (final candidate in _candidateColors()) {
      expect(chosenDistance + 1e-12, greaterThanOrEqualTo(nearest(candidate)));
    }
    expect(autoColor(const []), 0xFF0F83DE);
  });

  test('推荐六色互不相同', () {
    final colors = recommendedColors([presetColors.first]);
    expect(colors, hasLength(6));
    expect(colors.toSet(), hasLength(6));
  });

  test('色值解析完整匹配并输出不透明 ARGB，十六进制格式大写', () {
    expect(parseHexColor(' #abc '), 0xFFAABBCC);
    expect(parseHexColor('#3A7bD5'), 0xFF3A7BD5);
    expect(parseHexColor('09aeae'), 0xFF09AEAE);
    expect(hexOf(0x120f83de), '#0F83DE');
    for (final input in ['', '#', '#abcd', '#12345', '#1234567', '##123456', '12 3456', '0x123456']) {
      expect(parseHexColor(input), isNull, reason: input);
    }
  });

  test('最近颜色名称只返回阈值内的最近项', () {
    final colors = {'工作': 0xFF0F83DE, '学习': 0xFF4ADD8C};
    expect(closestName(0xFF0F83DE, colors), '工作');
    expect(closestName(0xFF1084DF, colors), '工作');
    expect(closestName(0xFFFF00FF, colors), isNull);
    expect(closestName(0xFF0F83DE, colors, threshold: 0), isNull);
  });

  test('精选颜色：20 个、正常视觉下两两色差 ≥ 0.05（没有近似重复；红绿色弱下 20 个无法都分开，由相近提示兜底）；新建默认取和现有最分得开的精选色，没有分类时是灰蓝', () {
    expect(paletteColors, hasLength(20));
    for (var i = 0; i < paletteColors.length; i++) {
      for (var j = i + 1; j < paletteColors.length; j++) {
        expect(deltaE(paletteColors[i], paletteColors[j]), greaterThanOrEqualTo(.05), reason: '${hexOf(paletteColors[i])} ${hexOf(paletteColors[j])}');
      }
    }
    expect(paletteAutoColor(const []), 0xFF4F7FC0);
    final pick = paletteAutoColor(const [0xFFC2607F, 0xFF4F7FC0]);
    expect(paletteColors, contains(pick));
    expect(deltaE(pick, 0xFFC2607F) > .1 && deltaE(pick, 0xFF4F7FC0) > .1, isTrue);
  });
}
