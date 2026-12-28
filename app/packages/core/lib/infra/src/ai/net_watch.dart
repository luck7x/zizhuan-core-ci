// 断网（docs/progress-plan.md §3）：请求报"网络"以后每隔几秒试一次连得上不；真断了就让执行者停下，一通马上接着做。
import 'dart:async';

class NetWatch {
  /// [reach]：现在连不连得上服务；[onBack]：断过、又通了。
  NetWatch({required this.reach, required this.onBack, this.waits = const [Duration(seconds: 2), Duration(seconds: 4), Duration(seconds: 8), Duration(seconds: 15)]});
  final Future<bool> Function() reach;
  final Future<void> Function() onBack;
  final List<Duration> waits; // 每次试之前等多久，最后一项一直用下去
  final _changes = StreamController<void>.broadcast();
  Timer? _timer;
  bool _probing = false, _closed = false;
  int _n = 0;

  /// 从什么时候断的；null = 通着（或者没理由怀疑）。
  int? lostSinceMs;

  /// 下一次什么时候试。
  int? nextProbeMs;
  bool get lost => lostSinceMs != null;
  Stream<void> get changes => _changes.stream;

  /// 有个请求报了网络错误：开始查。
  void suspect() {
    if (_closed || lost || _timer != null || _probing) return;
    _n = 0;
    unawaited(probe());
  }

  /// 现在就试一次（用户点了"现在就试"、App 回到前台）。返回通不通。
  Future<bool> probe() async {
    if (_closed || _probing) return !lost;
    _timer?.cancel();
    _timer = null;
    _probing = true;
    final ok = await reach().catchError((_) => false);
    _probing = false;
    if (_closed) return ok;
    if (ok) {
      final was = lost;
      lostSinceMs = nextProbeMs = null;
      _changes.add(null);
      if (was) await onBack();
      return true;
    }
    final now = DateTime.now().millisecondsSinceEpoch, wait = waits[_n < waits.length ? _n : waits.length - 1];
    _n++;
    lostSinceMs ??= now;
    nextProbeMs = now + wait.inMilliseconds;
    _timer = Timer(wait, () => unawaited(probe()));
    _changes.add(null);
    return false;
  }

  void close() {
    _closed = true;
    _timer?.cancel();
    unawaited(_changes.close());
  }
}
