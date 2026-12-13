enum ApiFormat { chat, responses, messages }

/// 服务地址只在末尾斜杠不同的情况下视为相同；请求端点也会移除这些斜杠。
bool sameModelServiceAddress(String a, String b) =>
    a.trim().replaceAll(RegExp(r'/+$'), '') == b.trim().replaceAll(RegExp(r'/+$'), '');

class ModelConfig {
  const ModelConfig({required this.baseUrl, required this.format, required this.model});
  /// 不内置任何模型服务（2026-12-07 用户定：安装包公开发布，地址、模型、密钥都由用户自己填）。没填好之前不发请求。
  static const defaults = ModelConfig(baseUrl: '', format: ApiFormat.messages, model: '');
  /// 地址和模型都填了（密钥另查）。
  bool get ready => baseUrl.trim().isNotEmpty && model.trim().isNotEmpty;
  /// settings.value_json 保存 toJson()；密钥仍由 App 的安全存储保存。
  static const settingName = 'model_config';
  final String baseUrl, model;
  final ApiFormat format;

  Map<String, Object?> toJson() => {'baseUrl': baseUrl, 'format': format.name, 'model': model};

  factory ModelConfig.fromJson(Map<String, Object?> j) => ModelConfig(
      baseUrl: j['baseUrl'] is String ? j['baseUrl'] as String : defaults.baseUrl,
      format: ApiFormat.values.firstWhere((f) => f.name == j['format'], orElse: () => defaults.format),
      model: j['model'] is String ? j['model'] as String : defaults.model);
  // 逐卡识别任务的配置指纹见 legacy/extraction 的 extractionConfigHash（原 hash，逐字节不变）。
}
