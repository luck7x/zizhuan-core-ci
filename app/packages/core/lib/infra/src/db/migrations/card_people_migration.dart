// v7 → v8（docs/people-plan.md S3）：卡级人物结果按现有 mentions 原样回填（mentions 就是当前的人物结果）。冻结的 SQL，不调用业务代码。
// id 沿用 mention 的 id；段序、段范围、证据标识（事件键）、来源版本与轮次取自所在事件；位置由 mention_spans 按起点排好。
import 'package:drift/drift.dart';

Future<void> backfillCardPeopleV8(GeneratedDatabase db) => db.customStatement(
      'INSERT INTO card_people (id, card_id, card_revision, run_id, segment, segment_start, segment_end, evidence_key, person_id, pending_key, '
      'role, surface, descriptor, source, selectors, spans_json) '
      'SELECT m.id, e.card_id, e.source_revision, e.source_run_id, e.ordinal, e.span_start, e.span_end, e.event_key, m.person_id, '
      'm.pending_person_key, m.role, m.surface, m.descriptor, m.source, m.selectors, '
      "COALESCE((SELECT json_group_array(json_array(x.span_start, x.span_end)) FROM "
      "(SELECT span_start, span_end FROM mention_spans WHERE mention_id = m.id ORDER BY span_start) x), '[]') "
      'FROM mentions m JOIN events e ON e.event_key = m.event_key ORDER BY m.rowid',
    );
