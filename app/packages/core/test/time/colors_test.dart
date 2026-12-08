// OKLab 色差、候选配色与色值解析测试（方案 §3.2、§8）。
import 'dart:math' as math;

import 'package:test/test.dart';
import 'package:zizhuan_core/time/src/domain/colors.dart';
import 'package:zizhuan_core/time/src/domain/presets.dart';

double _linear(int channel) {
  final value = channel / 255;
  return value <= 0.04045 ? value / 12.92 : math.pow((value + 0.055) / 1.055, 2.4).toDouble();
}

List<double> _linearRgb(int argb) => [_linear((argb >> 16) & 255), _linear((argb >> 8) & 255), _linear(argb & 255)];

List<double> _oklab(List<double> rgb) {
  final l = math.pow(0.4122214708 * rgb[0] + 0.5363325363 * rgb[1] + 0.0514459929 * rgb[2], 1 / 3).toDouble();
  final m = math.pow(0.2119034982 * rgb[0] + 0.6806995451 * rgb[1] + 0.1073969566 * rgb[2], 1 / 3).toDouble();
  final s = math.pow(0.0883024619 * rgb[0] + 0.2817188376 * rgb[1] + 0.6299787005 * rgb[2], 1 / 3).toDouble();
  return [
    0.2104542553 * l + 0.7936177850 * m - 0.0040720468 * s,
    1.9779984951 * l - 2.4285922050 * m + 0.4505937099 * s,
    0.0259040371 * l + 0.7827717662 * m - 0.8086757660 * s,
  ];
}

double _distance(List<double> a, List<double> b) => math.sqrt(
    math.pow(a[0] - b[0], 2) + math.pow(a[1] - b[1], 2) + math.pow(a[2] - b[2], 2));

List<double> _simulate(List<double> rgb, List<List<double>> matrix) => [
      for (final row in matrix)
        (row[0] * rgb[0] + row[1] * rgb[1] + row[2] * rgb[2]).clamp(0.0, 1.0),
    ];

const _deu = [
  [0.367322, 0.860646, -0.227968],
  [0.280085, 0.672501, 0.047413],
  [-0.011820, 0.042940, 0.968881],
];
const _pro = [
  [0.152286, 1.052583, -0.204868],
  [0.114503, 0.786281, 0.099216],
  [-0.003882, -0.048116, 1.051998],
];

double _simulatedDistance(int a, int b, List<List<double>> matrix) =>
    _distance(_oklab(_simulate(_linearRgb(a), matrix)), _oklab(_simulate(_linearRgb(b), matrix)));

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

  test('预设在正常视觉与两种色弱模拟下保持区分', () {
    for (var i = 0; i < presetColors.length; i++) {
      for (var j = i + 1; j < presetColors.length; j++) {
        final a = presetColors[i], b = presetColors[j];
        expect(deltaE(a, b), greaterThanOrEqualTo(0.15));
        expect(_simulatedDistance(a, b, _deu), greaterThanOrEqualTo(0.09));
        expect(_simulatedDistance(a, b, _pro), greaterThanOrEqualTo(0.09));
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

  test('精选颜色：20 个、正常视觉下两两色差 ≥ 0.06（没有近似重复；红绿色弱下 20 个无法都分开，由相近提示兜底）；新建默认取和现有最分得开的精选色，没有分类时是蓝', () {
    expect(paletteColors, hasLength(20));
    for (var i = 0; i < paletteColors.length; i++) {
      for (var j = i + 1; j < paletteColors.length; j++) {
        expect(deltaE(paletteColors[i], paletteColors[j]), greaterThanOrEqualTo(.06), reason: '${hexOf(paletteColors[i])} ${hexOf(paletteColors[j])}');
      }
    }
    expect(paletteAutoColor(const []), 0xFF0090FF);
    final pick = paletteAutoColor(const [0xFFE5484D, 0xFF0090FF]);
    expect(paletteColors, contains(pick));
    expect(colorDistance(pick, 0xFFE5484D) > .1 && colorDistance(pick, 0xFF0090FF) > .1, isTrue);
  });
}
