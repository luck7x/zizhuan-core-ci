// 看图写说明的模型调用（docs/card-images-plan.md §3）：一张卡这一版还没说明的图一次发出，每张前面一行拍摄时间、位置。
// 图片按接口格式放进用户消息（Messages：base64 image 块；Chat：image_url；Responses：input_image）。发的是存好的大图（长边 ≤ 1600），
// Claude 自己缩到 1568 以内，core 不解码图片。模型名、地址、密钥与想法任务相同，由装配注入。
import 'dart:convert';
import 'dart:typed_data';

import '../../../base/src/logical_day.dart';
import '../../../infra/src/ai/clients.dart';
import '../../../infra/src/ai/model_call.dart';
import '../../../infra/src/ai/model_config.dart';
import '../../../infra/src/ai/model_route.dart' show ModelEndpoint;

const imageCaptionPromptVersion = 'image_caption_v1';

const imageCaptionPrompt = '''你是日记 App 的看图助手。用户记日记时附了几张照片，请为每张图写一段说明，App 用它整理这一天、搜索。

规则：
- 每张图一条，index 是图的编号（从 1 开始），不漏、不多。
- caption：图里有什么、在做什么、什么场景，客观描述，不超过 60 字。不评价、不抒情、不猜心情。
- visible_text：图里看得清的文字照抄（招牌、票据、屏幕、菜单、金额、日期时间等），保留原文和数字，多处用"；"隔开，不超过 300 字；没有就填空字符串。
- 人物：不按长相猜身份、年龄、民族，不编名字，只写"一位男士""两个孩子"这样的描述。图里文字写着的名字可以照抄到 visible_text。
- 每张图前面有一行拍摄时间和位置（可能是"未知"）。位置只能用来说"可能在某地附近"，拿不准就不说；不要把时间、经纬度抄进 caption。''';

const imageCaptionSchema = {
  'type': 'object',
  'additionalProperties': false,
  'required': ['images'],
  'properties': {
    'images': {
      'type': 'array',
      'items': {
        'type': 'object',
        'additionalProperties': false,
        'required': ['index', 'caption', 'visible_text'],
        'properties': {
          'index': {'type': 'integer'},
          'caption': {'type': 'string'},
          'visible_text': {'type': 'string'},
        },
      },
    },
  },
};

/// 发给模型的一张图：大图字节与拍摄信息。
typedef CaptionImage = ({Uint8List bytes, int? takenUtcMs, double? lat, double? lon});

abstract interface class ImageCaptionModel {
  bool get hasCredentials;
  String get model;

  /// [tz] 用来写拍摄时间（卡片的输入时区）。[repair]：上一次的输出与校验错误，有就追加返修消息。
  /// [beforeRequest] 在真正发请求前调用（核对租约、预占额度）；它抛异常时原样抛出、不发请求。
  Future<ModelReply> request(List<CaptionImage> images, String tz,
      {(Object?, List<String>)? repair, required Future<void> Function() beforeRequest});
}

String _mime(Uint8List b) {
  if (b.length > 3 && b[0] == 0x89 && b[1] == 0x50) return 'image/png';
  if (b.length > 11 && b[8] == 0x57 && b[9] == 0x45 && b[10] == 0x42 && b[11] == 0x50) return 'image/webp';
  if (b.length > 2 && b[0] == 0x47 && b[1] == 0x49) return 'image/gif';
  return 'image/jpeg';
}

String _place(double? lat, double? lon) => lat == null || lon == null
    ? '未知'
    : '${lat >= 0 ? '北纬' : '南纬'} ${lat.abs().toStringAsFixed(2)}°，${lon >= 0 ? '东经' : '西经'} ${lon.abs().toStringAsFixed(2)}°';

/// "图N：拍摄于 …；位置 …"。
String captionImageLine(int n, CaptionImage img, String tz) {
  final t = img.takenUtcMs == null ? '未知' : utcMsToWall(tz, img.takenUtcMs!).toIso8601String().substring(0, 16).replaceFirst('T', ' ');
  return '图$n：拍摄于 $t；位置 ${_place(img.lat, img.lon)}';
}

/// 用户消息：每张图前一行说明，接着图片本身；按接口格式组装。
Map<String, Object?> captionUserMessage(ApiFormat format, List<CaptionImage> images, String tz) {
  Map<String, Object?> text(String t) => format == ApiFormat.responses ? {'type': 'input_text', 'text': t} : {'type': 'text', 'text': t};
  Map<String, Object?> image(Uint8List b) {
    final data = base64Encode(b), mime = _mime(b);
    return switch (format) {
      ApiFormat.messages => {'type': 'image', 'source': {'type': 'base64', 'media_type': mime, 'data': data}},
      ApiFormat.chat => {'type': 'image_url', 'image_url': {'url': 'data:$mime;base64,$data'}},
      ApiFormat.responses => {'type': 'input_image', 'image_url': 'data:$mime;base64,$data'},
    };
  }

  return {
    'role': 'user',
    'content': [
      for (final (i, img) in images.indexed) ...[text(captionImageLine(i + 1, img, tz)), image(img.bytes)],
      text('共 ${images.length} 张图，请逐张写说明。'),
    ],
  };
}

class ModelImageCaption implements ImageCaptionModel {
  ModelImageCaption(this.http, this.cfg, {required this.key, required this.model, this.timeout = const Duration(seconds: 300), this.fallbacks = const []});
  final List<ModelEndpoint> fallbacks; // 主模型彻底失败后依次试；图片的消息格式随接口格式变，只用格式相同的
  final ModelHttp http;
  final ModelConfig cfg; // 地址与接口格式沿用识别服务的设置
  final String key;
  @override
  final String model;
  final Duration timeout;

  @override
  bool get hasCredentials => key.trim().isNotEmpty;

  @override
  Future<ModelReply> request(List<CaptionImage> images, String tz,
      {(Object?, List<String>)? repair, required Future<void> Function() beforeRequest}) {
    final user = captionUserMessage(cfg.format, images, tz);
    return ModelCall(
      http,
      ModelConfig(baseUrl: cfg.baseUrl, format: cfg.format, model: model),
      key: key,
      systemPrompt: imageCaptionPrompt,
      jsonSchema: imageCaptionSchema,
      schemaName: imageCaptionPromptVersion,
      beforeRequest: beforeRequest,
      maxTokens: 4096,
      reasoningEffort: null,
      timeout: timeout,
      fallbacks: [for (final f in fallbacks) if (f.cfg.format == cfg.format) f],
    ).request([
      user,
      if (repair case (final raw, final errors)) ...[
        {'role': 'assistant', 'content': jsonEncode(raw)},
        {'role': 'user', 'content': '上一次的输出没有通过校验，请修正后重新输出完整的 JSON。错误：\n${errors.map((e) => '- $e').join('\n')}'},
      ],
    ]);
  }
}
