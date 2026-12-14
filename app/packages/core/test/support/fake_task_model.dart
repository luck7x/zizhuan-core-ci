// 关系抽取与画像测试共用的假模型：按顺序返回预先放好的回复，记下每次请求的消息。
import 'package:zizhuan_core/infra/src/ai/model_call.dart';
import 'package:zizhuan_core/people/src/ai/person_network_model.dart';

class FakeTaskModel implements StructuredTaskModel {
  FakeTaskModel([this.model = 'fake-model']);
  final replies = <ModelReply>[];
  ModelReply? always; // 放好的回复用完后一直返回它
  final calls = <List<Map<String, Object?>>>[];
  @override
  bool hasCredentials = true;
  @override
  final String model;

  @override
  Future<ModelReply> request(List<Map<String, Object?>> messages, {required Future<void> Function() beforeRequest}) async {
    await beforeRequest();
    calls.add(messages);
    return replies.isEmpty && always != null ? always! : replies.removeAt(0);
  }
}
