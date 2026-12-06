// v18 删掉的逐卡识别表与列（docs/extraction-retire-plan.md §8）。旧库升到当前版本后逐行比较时用：删掉的表不比（另断言它们已不在），
// 删掉的列从旧行里去掉再比。
const v18DroppedTables = {'event_identities', 'fact_identities', 'analysis_runs', 'run_outputs', 'user_overrides', 'events', 'temporal_mentions',
  'temporal_resolutions', 'milestones', 'milestone_people', 'relations', 'candidate_relations', 'occasion_groups', 'occasion_members'};

const v18DroppedColumns = {
  'cards': {'analysis_generation', 'current_run_id', 'projection_revision', 'analysis_state'},
  'user_relations': {'replaces_fact_key'},
};

/// 旧行去掉 v18 删掉的列（别的表原样返回）。
List<Map<String, Object?>> withoutV18Columns(String table, Iterable rows) => [
      for (final r in rows.cast<Map>())
        {for (final e in r.entries) if (!(v18DroppedColumns[table]?.contains(e.key) ?? false)) e.key as String: e.value},
    ];
