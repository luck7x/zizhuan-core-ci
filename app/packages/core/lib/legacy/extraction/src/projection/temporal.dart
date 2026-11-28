import 'dart:convert';

import '../../../../infra/src/db/store.dart';

/// S3 的同一解析结果既可指向事件，也可在 S5 建立身份后指向大事。
Future<void> projectTemporalMention(Store s, String eventKey, int segmentStart, Map m, String rulesVersion, {String? factKey}) async {
  final id = s.newId(), at = (m['at'] as List).cast<int>();
  await s.x('INSERT INTO temporal_mentions (id, event_key, span_start, span_end, surface, role, target, milestone_fact_key) VALUES (?, ?, ?, ?, ?, ?, ?, ?)',
      [id, eventKey, segmentStart + at[0], segmentStart + at[1], m['surface'], m['role'], factKey == null ? m['target'] : 'milestone', factKey]);
  await s.x('INSERT INTO temporal_resolutions (mention_id, status, anchor_policy, anchor_date, local_start, local_end, start_utc_ms, end_utc_ms, precision, candidates_json, reason, rules_version) '
      'VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)',
      [id, m['status'], m['anchor_policy'], m['anchor_date'], m['local_start'], m['local_end'], m['start_utc_ms'], m['end_utc_ms'], m['precision'],
        m['candidates'] == null ? null : jsonEncode(m['candidates']), m['reason'], rulesVersion]);
}
