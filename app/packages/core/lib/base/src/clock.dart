/// 时钟（可注入）：业务代码不直接调 DateTime.now()，测试用 [FakeClock] 推进时间。
abstract interface class Clock {
  int nowUtcMs();
}

class SystemClock implements Clock {
  const SystemClock();
  @override
  int nowUtcMs() => DateTime.now().toUtc().millisecondsSinceEpoch;
}

class FakeClock implements Clock {
  FakeClock(this.ms);
  int ms;
  @override
  int nowUtcMs() => ms;
  void advance(Duration d) => ms += d.inMilliseconds;
}
