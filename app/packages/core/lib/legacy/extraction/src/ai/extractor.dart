import '../../../../infra/src/ai/model_call.dart';

/// 抽取服务的接口（02 §3.4）。流水线只认这个接口；测试换假实现。
/// [repairErrors] 非空 = 结构修复请求：把上一次结果的校验错误回传给模型。
abstract interface class ChatExtractor {
  Future<ExtractReply> extract(String text, String inputIso, {List<String> repairErrors});
}

/// [error] 为空时 [raw] 是模型返回的 JSON（尚未校验）。与通用调用的结果同型。
typedef ExtractReply = ModelReply;
