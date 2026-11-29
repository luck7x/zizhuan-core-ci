enum ApiFormat { chat, responses, messages }

class ModelConfig {
  const ModelConfig({required this.baseUrl, required this.format, required this.model});
  // 2026-11-29 起 gemini 停用（用户），暂用 claude-haiku-4-5-20251001；走 Messages 格式：model-service 的 Chat Completions 对 Claude
  // 不执行 json_schema、还会被路由到别的模型，Messages 的强制工具调用输出符合 schema（docs/03 §1.7）。
  static const defaults = ModelConfig(baseUrl: 'https://host2.example.invalid/v1', format: ApiFormat.messages, model: 'claude-haiku-4-5-20251001');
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
