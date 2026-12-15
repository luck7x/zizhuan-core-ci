// 模型分工与候选链（docs/ai-service-plan.md §1–§2，2026-12-15）：三类任务（日常识别、整理一天、人物画像）各自的主模型与备用模型，
// 以及备用服务；由它们拼出每次调用的候选链。只是数据与纯函数，存取由 App 做。
import 'model_config.dart';
import 'model_route.dart';

enum ModelRole { daily, day, portrait }

/// settings 里的键。
const aiRolesSetting = 'ai_roles', backupServiceSetting = 'backup_service';

/// 一类任务的模型。model 为空 = 和日常识别相同（日常识别的主模型就是主服务设置里的模型，这里不存）；backup 为空 = 不用备用。
class RoleModels {
  const RoleModels({this.model = '', this.backup = ''});
  final String model, backup;
  Map<String, Object?> toJson() => {'model': model, 'backup': backup};
  static RoleModels fromJson(Object? j) => j is Map
      ? RoleModels(model: (j['model'] is String ? j['model'] as String : '').trim(), backup: (j['backup'] is String ? j['backup'] as String : '').trim())
      : const RoleModels();
}

class AiRoles {
  const AiRoles({this.daily = const RoleModels(), this.day = const RoleModels(), this.portrait = const RoleModels()});
  final RoleModels daily, day, portrait; // daily.model 不用（在主服务设置里）
  RoleModels of(ModelRole r) => switch (r) { ModelRole.daily => daily, ModelRole.day => day, ModelRole.portrait => portrait };
  AiRoles copyWith(ModelRole r, RoleModels m) =>
      AiRoles(daily: r == ModelRole.daily ? m : daily, day: r == ModelRole.day ? m : day, portrait: r == ModelRole.portrait ? m : portrait);
  Map<String, Object?> toJson() => {'daily': daily.toJson(), 'day': day.toJson(), 'portrait': portrait.toJson()};
  static AiRoles fromJson(Object? j) => j is Map
      ? AiRoles(daily: RoleModels.fromJson(j['daily']), day: RoleModels.fromJson(j['day']), portrait: RoleModels.fromJson(j['portrait']))
      : const AiRoles();
}

/// 备用服务：地址、接口格式、三类任务在它上面用的模型（空 = 和主服务上的主模型同名）。
class BackupService {
  const BackupService({this.baseUrl = '', this.format = ApiFormat.messages, this.models = const {}});
  final String baseUrl;
  final ApiFormat format;
  final Map<ModelRole, String> models;
  bool get ready => baseUrl.trim().startsWith('http');
  Map<String, Object?> toJson() => {'baseUrl': baseUrl, 'format': format.name, 'models': {for (final MapEntry(:key, :value) in models.entries) key.name: value}};
  static BackupService? fromJson(Object? j) {
    if (j is! Map || j['baseUrl'] is! String || (j['baseUrl'] as String).trim().isEmpty) return null;
    final m = j['models'] is Map ? j['models'] as Map : const {};
    return BackupService(
      baseUrl: (j['baseUrl'] as String).trim(),
      format: ApiFormat.values.firstWhere((f) => f.name == j['format'], orElse: () => ApiFormat.messages),
      models: {for (final r in ModelRole.values) if (m[r.name] is String && (m[r.name] as String).trim().isNotEmpty) r: (m[r.name] as String).trim()},
    );
  }
}

/// 一类任务实际用的主模型：日常识别 = 主服务设置里的模型；另外两类没填就和日常相同。
String primaryModel(ModelRole r, ModelConfig main, AiRoles roles) =>
    r == ModelRole.daily || roles.of(r).model.isEmpty ? main.model : roles.of(r).model;

/// 一类任务的备用模型（主服务上）：另外两类没单独填主模型时，连备用也和日常相同。
String backupModel(ModelRole r, AiRoles roles) =>
    r != ModelRole.daily && roles.of(r).model.isEmpty ? roles.daily.backup : roles.of(r).backup;

/// 主模型之后的候选（docs/ai-service-plan.md §2）：主服务备用模型 → 备用服务（这一类在备用服务上的模型，没填用主模型同名）。
List<ModelEndpoint> fallbacksFor(ModelRole r, ModelConfig main, String mainKey, AiRoles roles, {BackupService? backup, String? backupKey}) {
  final first = primaryModel(r, main, roles), second = backupModel(r, roles);
  return [
    if (second.isNotEmpty && second != first)
      ModelEndpoint(service: 'main', cfg: ModelConfig(baseUrl: main.baseUrl, format: main.format, model: second), key: mainKey),
    if (backup != null && backup.ready && (backupKey ?? '').trim().isNotEmpty)
      ModelEndpoint(service: 'backup', cfg: ModelConfig(baseUrl: backup.baseUrl, format: backup.format, model: backup.models[r] ?? first), key: backupKey!.trim()),
  ];
}
