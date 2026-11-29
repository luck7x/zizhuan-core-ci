// 一天的卡片只读快照与内容指纹：全天整理与想法两个一天任务共用（docs/thoughts-plan.md §1）。由原 day/src/day_summary_jobs.dart 搬来，SQL 与算法不变。
import 'dart:convert';

import 'package:crypto/crypto.dart';

import '../../infra/src/db/store.dart';

/// 内容指纹：这一天未删除卡片的 id:revision。不含提示词、模型、人物——这些变了不重新跑。
String dayContentHash(Iterable<({String id, int revision})> cards) {
  final xs = [for (final c in cards) '${c.id}:${c.revision}']..sort();
  return sha256.convert(utf8.encode(xs.join('\n'))).toString();
}

/// 这一天未删除的卡片，按输入时间排序。
Future<List<Row>> dayCards(Store s, String date) => s.q(
  'SELECT id, revision, content, input_utc_ms, input_tz, day_boundary_min FROM cards '
  'WHERE record_date=? AND deleted_utc_ms IS NULL ORDER BY input_utc_ms, id',
  [date],
);

String dayHashOf(List<Row> cards) =>
    dayContentHash([for (final c in cards) (id: c['id'] as String, revision: c['revision'] as int)]);
