// 用户要求重新整理的日子（redo_days，docs/control-plan.md §4）给各个任务看的两句话。排、推进、停下都在 assembly/redo.dart。
import '../db/store.dart';

/// 这一天的这个部分是用户要求重新整理的、还没做完：不受每天的请求额度限制。
Future<bool> redoing(Store s, String part, String date) async =>
    (await s.q('SELECT 1 FROM redo_days WHERE part=? AND logical_date=? AND done_utc_ms IS NULL', [part, date])).isNotEmpty;

/// 还有日子要重新认人、重新读：两个人之间的来龙去脉等都读完了再一起写，不一天写一遍。
Future<bool> redoReading(Store s) async =>
    (await s.q("SELECT 1 FROM redo_days WHERE part IN ('people','pronouns','notes') AND done_utc_ms IS NULL LIMIT 1")).isNotEmpty;
