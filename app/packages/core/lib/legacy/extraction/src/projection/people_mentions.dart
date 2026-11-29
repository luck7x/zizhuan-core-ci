// mentions 适配器（docs/people-plan.md S3）：按卡级人物结果一比一写 mentions / mention_spans（id 相同），
// 供还没切换的读取方用（今天页、人物页、日历、统计、事件线、搜索）；第 3 步删 mentions 时一起删。
import 'dart:convert';

import '../../../../infra/src/db/store.dart';

/// 在 rebuildProjection 的同一事务里、本卡的人物结果写好之后调用（本卡旧的 mentions 已随事件级联删除）。
Future<void> writeMentionsFromCardPeople(Store s, String cardId) async {
  for (final r in await s.q('SELECT * FROM card_people WHERE card_id=? ORDER BY rowid', [cardId])) {
    await s.x('INSERT INTO mentions (id, event_key, person_id, pending_person_key, role, surface, descriptor, source, selectors) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)',
        [r['id'], r['evidence_key'], r['person_id'], r['pending_key'], r['role'], r['surface'], r['descriptor'], r['source'], r['selectors']]);
    for (final a in (jsonDecode(r['spans_json'] as String) as List).cast<List>()) {
      await s.x('INSERT INTO mention_spans (mention_id, span_start, span_end) VALUES (?, ?, ?)', [r['id'], a[0], a[1]]);
    }
  }
}
