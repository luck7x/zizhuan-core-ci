// 正在进行的模型请求，给界面看（docs/progress-plan.md §2、§4）：到了哪一步、收到多少字、第几次发。只在内存里，请求结束就没了。
import 'dart:async';

import '../jobs/workers.dart' show JobScope;
import 'envelope.dart';

enum LivePhase {
  waiting, // 等前面的请求做完（同一个服务同时只发两个）
  sent, // 发出去了，还没开口
  thinking, // 在想（推理模型先想后写）
  writing, // 在写，边写边收
  pausing, // 这次没通，等一会儿再发
}

class LiveCall {
  LiveCall(this.task, this.startedMs);
  final String task; // 哪种任务：schemaName 去掉版本号（day_people、person_portrait、portrait_proof …）
  final int startedMs;
  String? jobId; // 替哪个后台任务发的（几件一起做时分得清）；聊天等不是后台任务的为空
  LivePhase phase = LivePhase.waiting;
  String model = '';
  bool backup = false; // 换到备用服务了
  int tries = 0; // 实际发了几次
  int chars = 0; // 这次收到多少字（想的不算）
  int lastMs = 0; // 上次收到东西是什么时候（0 = 还没收到）
  int? resumeMs; // pausing 时：什么时候再发
  ProviderErrorKind? error; // 上一次为什么没通
}

class LiveCalls {
  final _now = <LiveCall>[];
  final _changes = StreamController<void>.broadcast();
  List<LiveCall> get now => List.unmodifiable(_now);

  /// 开始、结束、换阶段时响一下；字数在涨不响（界面自己一秒看一眼）。
  Stream<void> get changes => _changes.stream;

  LiveCall begin(String schemaName) {
    final c = LiveCall(schemaName.replaceFirst(RegExp(r'_v\d+$'), ''), DateTime.now().millisecondsSinceEpoch)..jobId = JobScope.current?.jobId;
    _now.add(c);
    _changes.add(null);
    return c;
  }

  void phase(LiveCall c, LivePhase p) {
    if (c.phase == p) return;
    c.phase = p;
    _changes.add(null);
  }

  void end(LiveCall c) {
    _now.remove(c);
    _changes.add(null);
  }
}

/// 进程内共享。
final liveCalls = LiveCalls();
