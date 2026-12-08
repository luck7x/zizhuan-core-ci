// OKLab 色差、色弱模拟与确定性配色（方案 §3.2）。
import 'dart:math' as math;

class _Rgb {
  const _Rgb(this.r, this.g, this.b);
  final double r, g, b;
}

class _Lab {
  const _Lab(this.l, this.a, this.b);
  final double l, a, b;
}

class _Candidate {
  const _Candidate(this.hue, this.lightness, this.argb);
  final int hue;
  final double lightness;
  final int argb;
}

double _linear(int channel) {
  final value = channel / 255;
  return value <= 0.04045 ? value / 12.92 : math.pow((value + 0.055) / 1.055, 2.4).toDouble();
}

double _srgb(double channel) {
  final value = channel <= 0.0031308 ? channel * 12.92 : 1.055 * math.pow(channel, 1 / 2.4) - 0.055;
  return value.toDouble();
}

_Rgb _rgb(int argb) => _Rgb(_linear((argb >> 16) & 0xFF), _linear((argb >> 8) & 0xFF), _linear(argb & 0xFF));

_Lab _oklab(_Rgb rgb) {
  final l = math.pow(0.4122214708 * rgb.r + 0.5363325363 * rgb.g + 0.0514459929 * rgb.b, 1 / 3).toDouble();
  final m = math.pow(0.2119034982 * rgb.r + 0.6806995451 * rgb.g + 0.1073969566 * rgb.b, 1 / 3).toDouble();
  final s = math.pow(0.0883024619 * rgb.r + 0.2817188376 * rgb.g + 0.6299787005 * rgb.b, 1 / 3).toDouble();
  return _Lab(
    0.2104542553 * l + 0.7936177850 * m - 0.0040720468 * s,
    1.9779984951 * l - 2.4285922050 * m + 0.4505937099 * s,
    0.0259040371 * l + 0.7827717662 * m - 0.8086757660 * s,
  );
}

double _distance(_Lab a, _Lab b) => math.sqrt(math.pow(a.l - b.l, 2) + math.pow(a.a - b.a, 2) + math.pow(a.b - b.b, 2));

_Rgb _simulate(_Rgb rgb, List<List<double>> matrix) {
  double clamp(double value) => value < 0 ? 0 : value > 1 ? 1 : value;
  return _Rgb(
    clamp(matrix[0][0] * rgb.r + matrix[0][1] * rgb.g + matrix[0][2] * rgb.b),
    clamp(matrix[1][0] * rgb.r + matrix[1][1] * rgb.g + matrix[1][2] * rgb.b),
    clamp(matrix[2][0] * rgb.r + matrix[2][1] * rgb.g + matrix[2][2] * rgb.b),
  );
}

const _deuteranopia = [
  [0.367322, 0.860646, -0.227968],
  [0.280085, 0.672501, 0.047413],
  [-0.011820, 0.042940, 0.968881],
];
const _protanopia = [
  [0.152286, 1.052583, -0.204868],
  [0.114503, 0.786281, 0.099216],
  [-0.003882, -0.048116, 1.051998],
];

/// 仅忽略 alpha 的 OKLab 欧氏距离 ΔE。
double deltaE(int a, int b) => _distance(_oklab(_rgb(a)), _oklab(_rgb(b)));

/// 正常视觉与两种红绿色弱模拟距离中的最小加权值。
double colorDistance(int a, int b) {
  final rgbA = _rgb(a);
  final rgbB = _rgb(b);
  final normal = _distance(_oklab(rgbA), _oklab(rgbB));
  final deu = _distance(_oklab(_simulate(rgbA, _deuteranopia)), _oklab(_simulate(rgbB, _deuteranopia)));
  final pro = _distance(_oklab(_simulate(rgbA, _protanopia)), _oklab(_simulate(rgbB, _protanopia)));
  return math.min(normal, math.min(1.6 * deu, 1.6 * pro)).toDouble();
}

int _toArgb(_Rgb rgb) {
  int channel(double value) => (_srgb(value).clamp(0.0, 1.0) * 255).round();
  return 0xFF000000 | (channel(rgb.r) << 16) | (channel(rgb.g) << 8) | channel(rgb.b);
}

_Rgb _fromOklch(double lightness, double chroma, int hue) {
  final radians = hue * math.pi / 180;
  final a = chroma * math.cos(radians);
  final b = chroma * math.sin(radians);
  final l = math.pow(lightness + 0.3963377774 * a + 0.2158037573 * b, 3).toDouble();
  final m = math.pow(lightness - 0.1055613458 * a - 0.0638541728 * b, 3).toDouble();
  final s = math.pow(lightness - 0.0894841775 * a - 1.2914855480 * b, 3).toDouble();
  return _Rgb(
    4.0767416621 * l - 3.3077115913 * m + 0.2309699292 * s,
    -1.2684380046 * l + 2.6097574011 * m - 0.3413193965 * s,
    -0.0041960863 * l - 0.7034186147 * m + 1.7076147010 * s,
  );
}

bool _inGamut(_Rgb rgb) => rgb.r >= 0 && rgb.r <= 1 && rgb.g >= 0 && rgb.g <= 1 && rgb.b >= 0 && rgb.b <= 1;

List<_Candidate> _buildCandidates() {
  final result = <_Candidate>[];
  for (var hue = 0; hue < 360; hue += 5) {
    for (var lightnessStep = 0; lightnessStep <= 7; lightnessStep++) {
      final lightness = 0.52 + 0.04 * lightnessStep;
      var chromaStep = 0;
      _Rgb rgb;
      while (true) {
        final chroma = 0.17 - 0.005 * chromaStep;
        rgb = _fromOklch(lightness, chroma, hue);
        if (_inGamut(rgb) || chromaStep >= 34) break;
        chromaStep++;
      }
      result.add(_Candidate(hue, lightness, _toArgb(rgb)));
    }
  }
  return result;
}

final List<_Candidate> _candidates = _buildCandidates();
const _emptyDefault = 0xFF0F83DE;

int autoColor(Iterable<int> existing) {
  final colors = existing.toList();
  if (colors.isEmpty) return _emptyDefault;
  _Candidate? best;
  var bestDistance = double.negativeInfinity;
  for (final candidate in _candidates) {
    var nearest = double.infinity;
    for (final color in colors) {
      nearest = math.min(nearest, colorDistance(candidate.argb, color)).toDouble();
    }
    final old = best;
    final better = old == null || nearest > bestDistance ||
        (nearest == bestDistance && (candidate.hue < old.hue ||
            (candidate.hue == old.hue && (candidate.lightness < old.lightness ||
                (candidate.lightness == old.lightness && candidate.argb < old.argb))))) ;
    if (better) {
      best = candidate;
      bestDistance = nearest;
    }
  }
  return best!.argb;
}

List<int> recommendedColors(Iterable<int> existing, {int count = 6}) {
  final used = existing.toList();
  final result = <int>[];
  for (var i = 0; i < count; i++) {
    final color = autoColor(used);
    result.add(color);
    used.add(color);
  }
  return result;
}

/// 分类可选的精选颜色（2026-12-07 用户定：要舒服、成一个系列）：和预设同一组柔和的"灰调"色。
/// 上两行是标准色（8 个预设色 + 梅紫、暖灰），下两行是同色相的浅色版；按色相排，面板上 5 个一行。正常视觉两两 OKLab 距离 ≥ 0.05。
const paletteColors = [
  0xFFC2607F, 0xFFD9824A, 0xFFC99A2E, 0xFF7C964C, 0xFF4E9A7C, // 灰玫瑰、陶土橙、芥末黄、橄榄绿、鼠尾草绿
  0xFF4398A9, 0xFF4F7FC0, 0xFF997ABE, 0xFF9F6392, 0xFF8E8479, // 灰青、灰蓝、灰紫、梅紫、暖灰
  0xFFE191A8, 0xFFF8B187, 0xFFE4BF74, 0xFFA7BD83, 0xFF86BFA6, // 浅玫瑰、浅陶土、浅芥末、浅橄榄、浅鼠尾草
  0xFF80BECB, 0xFF81A7DC, 0xFFBEA6DD, 0xFFC190B5, 0xFFB4ACA3, // 浅灰青、浅灰蓝、浅灰紫、浅梅紫、浅暖灰
];

/// 新建分类的默认颜色：精选颜色里和现有颜色最分得开的那个（平手取靠前的）；精选的都和现有很接近（最小色差 < 0.06）时退回 [autoColor]。
int paletteAutoColor(Iterable<int> existing) {
  final colors = existing.toList();
  if (colors.isEmpty) return paletteColors[6]; // 灰蓝
  var best = paletteColors.first, bestDistance = double.negativeInfinity;
  for (final candidate in paletteColors) {
    var nearest = double.infinity;
    for (final color in colors) {
      nearest = math.min(nearest, colorDistance(candidate, color)).toDouble();
    }
    if (nearest > bestDistance) {
      best = candidate;
      bestDistance = nearest;
    }
  }
  return bestDistance < 0.06 ? autoColor(colors) : best;
}

int? parseHexColor(String input) {
  final match = RegExp(r'^#?([0-9a-fA-F]{3}|[0-9a-fA-F]{6})$').firstMatch(input.trim());
  if (match == null) return null;
  var hex = match.group(1)!;
  if (hex.length == 3) {
    hex = hex.split('').map((digit) => '$digit$digit').join();
  }
  return 0xFF000000 | int.parse(hex, radix: 16);
}

String hexOf(int argb) {
  final value = argb & 0xFFFFFF;
  return '#${value.toRadixString(16).padLeft(6, '0').toUpperCase()}';
}

/// 改色时的"和某某很接近"提示：按正常视觉的色差（2026-12-07 换成柔和色后，按色弱加权会让预设色之间也互相提示）。
String? closestName(int color, Map<String, int> othersByName, {double threshold = 0.06}) {
  String? closest;
  var distance = threshold;
  for (final entry in othersByName.entries) {
    final candidate = deltaE(color, entry.value);
    if (candidate < distance) {
      closest = entry.key;
      distance = candidate;
    }
  }
  return closest;
}
