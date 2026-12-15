// 每次实际模型请求的记录（docs/ai-service-plan.md §1、§4，2026-12-15）：api_calls 表早就建了，之前一直没用。
// 设置页的"运行情况"和模型旁边的成功率从这里算；只留 7 天。
import '../db/store.dart';

const apiCallsKeep = Duration(days: 7);

/// 记一次请求。[error] 为空 = 拿到了可用的回复。
Future<void> recordApiCall(Store s,
        {required String service, required String model, int? status, String? error, required int ms, int? inputTokens, int? outputTokens}) =>
    s.x('INSERT INTO api_calls (id, service, model, http_status, error_class, duration_ms, input_tokens, output_tokens, at_utc_ms) VALUES (?,?,?,?,?,?,?,?,?)',
        [s.newId(), service, model, status, error, ms, inputTokens, outputTokens, s.now]);

Future<void> pruneApiCalls(Store s) => s.x('DELETE FROM api_calls WHERE at_utc_ms < ?', [s.now - apiCallsKeep.inMilliseconds]);

class ApiCallStat {
  const ApiCallStat({required this.service, required this.model, required this.calls, required this.ok, required this.medianMs, required this.lastError});
  final String service, model;
  final int calls, ok, medianMs;
  final String? lastError; // 最近一次失败的错误类别
  double get rate => calls == 0 ? 0 : ok / calls;
}

/// 最近 [window] 里每个（服务, 模型）的请求数、成功数、成功请求的中位耗时。
Future<List<ApiCallStat>> apiCallStats(Store s, {Duration window = const Duration(hours: 24)}) async {
  final rows = await s.q('SELECT service, model, error_class, duration_ms FROM api_calls WHERE at_utc_ms >= ? ORDER BY at_utc_ms',
      [s.now - window.inMilliseconds]);
  final by = <(String, String), List<Row>>{};
  for (final r in rows) {
    by.putIfAbsent((r['service'] as String, (r['model'] as String?) ?? ''), () => []).add(r);
  }
  return [
    for (final MapEntry(key: (service, model), value: rs) in by.entries)
      () {
        final good = [for (final r in rs) if (r['error_class'] == null) (r['duration_ms'] as int?) ?? 0]..sort();
        final failed = [for (final r in rs) if (r['error_class'] != null) r['error_class'] as String];
        return ApiCallStat(service: service, model: model, calls: rs.length, ok: good.length,
            medianMs: good.isEmpty ? 0 : good[good.length ~/ 2], lastError: failed.isEmpty ? null : failed.last);
      }(),
  ];
}
