enum ApiFormat { chat, responses, messages }

class ModelConfig {
  const ModelConfig({required this.baseUrl, required this.format, required this.model});
  // model-service 2026-11-20 起没有 openai/gpt-oss-120b；用户自用 gemini-3.5-flash-lite（不思考，单卡约 4 s）
  static const defaults = ModelConfig(baseUrl: 'https://host2.example.invalid/v1', format: ApiFormat.chat, model: 'gemini-3.5-flash-lite');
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
