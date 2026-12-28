// 并发数量（docs/progress-plan.md §7）：几种活各有各的次序，同一种活也能几件一起做，合起来不超过 [Workers.limit] 件。
// 一个人手领到一件，就再叫一个人手来看看还有没有（[KindJobQueue.claim] 经 [JobScope] 说一声）；没有可做的就散，不空转。
// 前一步都做完才轮得到的（来龙去脉等日子读完、画像等来龙去脉写完）由最后做完的那个人手接着排出来，再一个叫一个。
import 'dart:async';
import 'dart:math' as math;

/// 一个人手正在做哪一件：放在 Zone 里，领取任务和发请求的地方都能看到，不用一层层传。
class JobScope {
  JobScope(this._onClaim);
  static final _key = Object();
  static JobScope? get current => Zone.current[_key] as JobScope?;
  final void Function() _onClaim;
  String? jobId;

  void claimed(String id) {
    jobId = id;
    _onClaim();
  }
}

class Workers {
  /// [open]：还能不能领新的（停下了、断着网就不领）；[after]：每做完一件以后。
  Workers({required this.open, required this.after, this._limit = 4});
  final bool Function() open;
  final Future<void> Function() after;
  final _steps = <String, ({Future<bool> Function() step, bool single})>{}, _hands = <String, int>{}, _going = <Future<void>>{};
  int _limit, _claimed = 0;

  int get limit => _limit;
  set limit(int n) => _limit = math.max(1, n);

  /// 这种活有新的了：叫一个人手来看。[step] 做一件，没有可做的返回 false；[single] = 这种活同时只做一件。
  void start(String name, Future<bool> Function() step, {bool single = false}) {
    _steps[name] = (step: step, single: single);
    _hire(name);
  }

  void _hire(String name) {
    final (:step, :single) = _steps[name]!;
    final n = _hands[name] ?? 0;
    // 每种活至少有一个人手，不会被别的活占满；多出来的人手合起来受 [limit] 管
    if (!open() || n > 0 && (single || n >= _limit || _claimed >= _limit)) return;
    _hands[name] = n + 1;
    late final Future<void> f;
    f = _work(name, step).whenComplete(() {
      _hands[name] = _hands[name]! - 1;
      _going.remove(f);
    });
    _going.add(f);
  }

  Future<void> _work(String name, Future<bool> Function() step) {
    final scope = JobScope(() {
      _claimed++;
      _hire(name);
    });
    return runZoned(() async {
      try {
        // 并发数量调小了：多出来的人手做完手上这件就散
        while (open() && !(_hands[name]! > 1 && _claimed >= _limit)) {
          final bool did;
          try {
            did = await step();
          } finally {
            if (scope.jobId != null) _claimed--;
            scope.jobId = null;
          }
          if (!did) break;
          await after();
        }
      } catch (_) {
        // 执行器自身的异常不该出现；出现时这个人手散掉，任务靠租约过期与下一次再叫时恢复
      }
    }, zoneValues: {JobScope._key: scope});
  }

  /// 等手上的都做完。
  Future<void> drain() async {
    while (_going.isNotEmpty) {
      await Future.wait(_going.toList());
    }
  }
}
