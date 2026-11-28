-- 自转（交集日记）数据库 schema v1（权威 DDL；06 为说明文档）
-- 校验：python3 lab/schema-check/check_schema.py（在内存 SQLite 中建库并运行约束反例）
-- 约定：主键 UUIDv7 文本；时间 *_utc_ms（UTC 毫秒）；本地日期 'YYYY-MM-DD'；文本位置 UTF-16 [start,end)
-- 每个连接打开后执行：PRAGMA foreign_keys = ON;
-- 分层：R = 原文层，I = 身份层，A = 识别层（每轮不可变），H = 人工层，P = 投影层（可重建），O = 运行层

------------------------------------------------------------------ R 原文层
CREATE TABLE cards (
  id TEXT PRIMARY KEY,
  content TEXT NOT NULL CHECK (length(content) > 0),
  input_utc_ms INTEGER NOT NULL,
  input_tz TEXT NOT NULL,
  input_offset_min INTEGER NOT NULL,
  record_date TEXT NOT NULL,
  day_boundary_min INTEGER NOT NULL CHECK (day_boundary_min BETWEEN 0 AND 360),
  revision INTEGER NOT NULL DEFAULT 1 CHECK (revision >= 1),
  analysis_generation INTEGER NOT NULL DEFAULT 1 CHECK (analysis_generation >= 1),
  current_run_id TEXT REFERENCES analysis_runs(id) DEFERRABLE INITIALLY DEFERRED,
  projection_revision INTEGER,                         -- 当前投影来自哪个 revision（N4）
  analysis_state TEXT NOT NULL CHECK (analysis_state IN
    ('queued','running','done','partial','fallback','failed','paused','too_long')),
  created_utc_ms INTEGER NOT NULL,
  updated_utc_ms INTEGER NOT NULL,
  deleted_utc_ms INTEGER,
  purge_after_utc_ms INTEGER,
  CHECK ((deleted_utc_ms IS NULL) = (purge_after_utc_ms IS NULL))
);
CREATE INDEX cards_record_date ON cards(record_date) WHERE deleted_utc_ms IS NULL;
CREATE INDEX cards_purge ON cards(purge_after_utc_ms) WHERE purge_after_utc_ms IS NOT NULL;

CREATE TABLE card_revisions (
  card_id TEXT NOT NULL REFERENCES cards(id) ON DELETE CASCADE,
  revision INTEGER NOT NULL,
  content TEXT NOT NULL,
  input_utc_ms INTEGER NOT NULL,
  input_tz TEXT NOT NULL,
  input_offset_min INTEGER NOT NULL,
  edited_utc_ms INTEGER NOT NULL,
  PRIMARY KEY (card_id, revision)
);

CREATE TABLE drafts (                                  -- 写面板草稿（N9）
  id TEXT PRIMARY KEY CHECK (id = 'main'),
  content TEXT NOT NULL,
  input_utc_ms INTEGER,                                -- 用户改过的输入时间（补记）
  generation INTEGER NOT NULL,                         -- 每次成功保存卡片后 +1；迟到写入按 generation 拒绝
  updated_utc_ms INTEGER NOT NULL
);

------------------------------------------------------------------ I 身份层（持久，不随投影清空；B1）
CREATE TABLE event_identities (
  event_key TEXT PRIMARY KEY,
  card_id TEXT NOT NULL REFERENCES cards(id) ON DELETE CASCADE,
  anchor_revision INTEGER NOT NULL,                    -- 锚点所在 revision；编辑后经映射更新
  anchor_start INTEGER NOT NULL,
  anchor_end INTEGER NOT NULL,
  anchor_text TEXT NOT NULL,
  anchor_before TEXT NOT NULL,
  anchor_after TEXT NOT NULL,
  state TEXT NOT NULL CHECK (state IN ('active','retired','needs_review')),
  created_utc_ms INTEGER NOT NULL,
  CHECK (anchor_end > anchor_start)
);
CREATE INDEX event_identities_card ON event_identities(card_id, state);

CREATE TABLE fact_identities (                         -- 他的大事、AI 关系的稳定键（N5、N7）
  fact_key TEXT PRIMARY KEY,
  kind TEXT NOT NULL CHECK (kind IN ('milestone','relation')),
  card_id TEXT NOT NULL REFERENCES cards(id) ON DELETE CASCADE,
  signature TEXT NOT NULL,                             -- 见 06 §2.3（大事含来源事件与序号；手动新增含覆盖 id）
  state TEXT NOT NULL CHECK (state IN ('active','retired')),
  created_utc_ms INTEGER NOT NULL,
  UNIQUE (kind, card_id, signature)
);

------------------------------------------------------------------ A 识别层（每轮写入后不可修改）
CREATE TABLE analysis_runs (
  id TEXT PRIMARY KEY,
  card_id TEXT NOT NULL REFERENCES cards(id) ON DELETE CASCADE,
  card_revision INTEGER NOT NULL,
  generation INTEGER NOT NULL,
  config_hash TEXT NOT NULL,
  content_sha256 TEXT NOT NULL,
  prompt_version TEXT, schema_version TEXT, time_rules_version TEXT,
  chat_model TEXT, decision_model TEXT, embed_model TEXT,
  outcome TEXT CHECK (outcome IN ('done','partial','fallback','failed','superseded')),
  stages_json TEXT NOT NULL,
  started_utc_ms INTEGER NOT NULL,
  finished_utc_ms INTEGER
);
CREATE INDEX analysis_runs_card ON analysis_runs(card_id, card_revision);

CREATE TABLE run_outputs (
  run_id TEXT NOT NULL REFERENCES analysis_runs(id) ON DELETE CASCADE,
  stage TEXT NOT NULL,
  payload_json TEXT NOT NULL,
  dropped_items_json TEXT,
  PRIMARY KEY (run_id, stage)
);

------------------------------------------------------------------ H 人工层
CREATE TABLE people (
  id TEXT PRIMARY KEY,
  display_name TEXT NOT NULL CHECK (length(display_name) > 0),
  palette_id INTEGER NOT NULL CHECK (palette_id BETWEEN 0 AND 11),
  color_light_argb INTEGER,
  color_dark_argb INTEGER,
  is_self INTEGER NOT NULL DEFAULT 0 CHECK (is_self IN (0,1)),
  note TEXT,
  met_on TEXT,
  merged_into TEXT REFERENCES people(id),
  confirmed_utc_ms INTEGER NOT NULL,
  archived_utc_ms INTEGER
);
CREATE UNIQUE INDEX people_single_self ON people(is_self) WHERE is_self = 1;

CREATE TABLE person_aliases (
  id TEXT PRIMARY KEY,
  person_id TEXT NOT NULL REFERENCES people(id),
  alias TEXT NOT NULL,
  alias_norm TEXT NOT NULL,
  scope TEXT NOT NULL DEFAULT 'global' CHECK (scope IN ('global','with_context')),
  context_person_id TEXT REFERENCES people(id),
  source TEXT NOT NULL CHECK (source IN ('user','confirm')),
  origin_command_id TEXT REFERENCES command_log(id) ON DELETE SET NULL,      -- N1
  revoked_by_command_id TEXT REFERENCES command_log(id) ON DELETE SET NULL,
  revoked_utc_ms INTEGER,
  created_utc_ms INTEGER NOT NULL,
  CHECK ((scope = 'with_context') = (context_person_id IS NOT NULL))
);
CREATE INDEX person_aliases_norm ON person_aliases(alias_norm);
CREATE UNIQUE INDEX person_aliases_unique ON person_aliases(person_id, alias_norm, scope, IFNULL(context_person_id, '')) WHERE revoked_utc_ms IS NULL;

CREATE TABLE user_relations (                          -- 用户新建或修改过的关系（含"我"与他人的关系）；N5
  relation_key TEXT PRIMARY KEY,
  a_person_id TEXT NOT NULL REFERENCES people(id),
  b_person_id TEXT NOT NULL REFERENCES people(id),
  kind TEXT NOT NULL,
  directed INTEGER NOT NULL CHECK (directed IN (0,1)),
  period TEXT NOT NULL DEFAULT 'unknown' CHECK (period IN ('current','past','unknown')),
  valid_from TEXT, valid_to TEXT,
  label TEXT,                                          -- 显示用，如"同门""导师"
  replaces_fact_key TEXT REFERENCES fact_identities(fact_key) ON DELETE SET NULL,   -- 由修改 AI 关系而来时
  origin_command_id TEXT REFERENCES command_log(id) ON DELETE SET NULL,      -- N1：哪个命令创建的
  revoked_by_command_id TEXT REFERENCES command_log(id) ON DELETE SET NULL,  -- N1：哪个命令把它作废的
  state TEXT NOT NULL CHECK (state IN ('active','revoked')),
  created_utc_ms INTEGER NOT NULL,
  CHECK (a_person_id <> b_person_id),
  CHECK (directed = 1 OR a_person_id < b_person_id),   -- 无向关系两端按 id 排序（N7）
  CHECK ((state = 'revoked') = (revoked_by_command_id IS NOT NULL) OR revoked_by_command_id IS NULL)
);
CREATE INDEX user_relations_a ON user_relations(a_person_id, state);
CREATE INDEX user_relations_b ON user_relations(b_person_id, state);

CREATE TABLE user_overrides (                          -- 06 §3
  id TEXT PRIMARY KEY,
  card_id TEXT NOT NULL REFERENCES cards(id) ON DELETE CASCADE,
  base_revision INTEGER NOT NULL,
  target_kind TEXT NOT NULL CHECK (target_kind IN (
    'segmentation','event_time','event_tense','event_summary',
    'mention','mention_add','person_binding',
    'milestone','relation','thread_link','occasion')),
  event_key TEXT REFERENCES event_identities(event_key) ON DELETE CASCADE,
  fact_key TEXT REFERENCES fact_identities(fact_key) ON DELETE CASCADE,
  thread_id TEXT REFERENCES threads(id),
  anchor_start INTEGER, anchor_end INTEGER, anchor_text TEXT, anchor_before TEXT, anchor_after TEXT,
  target_signature TEXT,                               -- 段内对象选择器（06 §3.2）：锚点只定位到段，这里定位到段内唯一对象；匹配不到或多于一个 → needs_review
  operation TEXT NOT NULL CHECK (operation IN ('set','add','delete','reset')),
  value_json TEXT,
  remap_state TEXT NOT NULL DEFAULT 'ok' CHECK (remap_state IN ('ok','remapped','needs_review','orphaned')),
  created_utc_ms INTEGER NOT NULL,
  revoked_utc_ms INTEGER,                              -- 被撤销（5 秒撤销、"撤回这次修改"、reset 清除）
  origin_command_id TEXT REFERENCES command_log(id) ON DELETE SET NULL,
  revoked_by_command_id TEXT REFERENCES command_log(id) ON DELETE SET NULL,
  CHECK ((operation IN ('set','add')) = (value_json IS NOT NULL)),
  CHECK (target_kind NOT IN ('mention','mention_add','person_binding') OR target_signature IS NOT NULL),
  CHECK ((revoked_utc_ms IS NULL) = (revoked_by_command_id IS NULL) OR revoked_by_command_id IS NULL)
);
CREATE INDEX user_overrides_card ON user_overrides(card_id, created_utc_ms) WHERE revoked_utc_ms IS NULL;

CREATE TABLE rejection_rules (
  id TEXT PRIMARY KEY,
  kind TEXT NOT NULL CHECK (kind IN ('not_a_person','relation','new_thread','occasion','milestone','thread_link')),
  rule_key TEXT NOT NULL,                             -- 不用 key：Drift 的 SQL 解析器把 key 当关键字，会静默丢掉该列
  rejected_utc_ms INTEGER NOT NULL,
  expires_utc_ms INTEGER,
  revoked_utc_ms INTEGER,
  origin_command_id TEXT REFERENCES command_log(id) ON DELETE SET NULL,      -- N1
  revoked_by_command_id TEXT REFERENCES command_log(id) ON DELETE SET NULL
);
CREATE UNIQUE INDEX rejection_rules_active ON rejection_rules(kind, rule_key) WHERE revoked_utc_ms IS NULL;

CREATE TABLE threads (
  id TEXT PRIMARY KEY,
  title TEXT NOT NULL,
  summary TEXT,
  status TEXT NOT NULL CHECK (status IN ('active','no_followup','paused','ended')),   -- 缓存，可由历史重算
  started_utc_ms INTEGER,
  remind_exempt INTEGER NOT NULL DEFAULT 0 CHECK (remind_exempt IN (0,1)),
  created_utc_ms INTEGER NOT NULL,
  archived_utc_ms INTEGER
);
CREATE TABLE thread_aliases (
  id TEXT PRIMARY KEY,
  thread_id TEXT NOT NULL REFERENCES threads(id),
  alias TEXT NOT NULL,
  alias_norm TEXT NOT NULL,
  created_utc_ms INTEGER NOT NULL
);
CREATE INDEX thread_aliases_norm ON thread_aliases(alias_norm);
CREATE TABLE thread_status_history (                   -- 只追加
  id TEXT PRIMARY KEY,
  thread_id TEXT NOT NULL REFERENCES threads(id),
  status TEXT NOT NULL CHECK (status IN ('active','no_followup','paused','ended')),
  effective_utc_ms INTEGER NOT NULL,
  recorded_utc_ms INTEGER NOT NULL,
  source TEXT NOT NULL CHECK (source IN ('diary_explicit','user','system')),
  reason TEXT CHECK (reason IN ('start','stale','resume','correction','manual','checkin')),
  evidence_event_key TEXT REFERENCES event_identities(event_key) ON DELETE SET NULL,
  note TEXT
);
CREATE INDEX thread_status_history_t ON thread_status_history(thread_id, effective_utc_ms, recorded_utc_ms);

CREATE TABLE settings (name TEXT PRIMARY KEY, value_json TEXT NOT NULL);

CREATE TABLE command_log (                             -- N1：每个用户命令一行；撤销 = 按本表反向执行
  id TEXT PRIMARY KEY,
  kind TEXT NOT NULL,                                  -- 07 §3 的命令名，如 editRelation、resetOverride
  card_id TEXT REFERENCES cards(id) ON DELETE CASCADE,   -- 彻底删卡时连同参数（可能含原文）一起删除
  args_json TEXT NOT NULL,                             -- 含卡片原文或其片段的命令必须填 card_id；30 天后清空为 '{}'
  expected_revision INTEGER,
  created_utc_ms INTEGER NOT NULL,
  undone_utc_ms INTEGER,
  undone_by_command_id TEXT REFERENCES command_log(id) ON DELETE SET NULL
);

CREATE TABLE calibration_examples (
  id TEXT PRIMARY KEY,
  task TEXT NOT NULL CHECK (task IN ('thread_link','thread_kind','occasion','person_resolve')),
  sample_kind TEXT NOT NULL CHECK (sample_kind IN ('correction','random_audit')),
  card_id TEXT REFERENCES cards(id) ON DELETE CASCADE,
  config_hash TEXT NOT NULL,
  model TEXT, model_choice TEXT, model_p REAL, model_confidence REAL,
  user_label TEXT,
  at_utc_ms INTEGER NOT NULL
);

------------------------------------------------------------------ P 投影层（rebuild_projection 可整体重建）
CREATE TABLE events (
  event_key TEXT PRIMARY KEY REFERENCES event_identities(event_key) ON DELETE CASCADE,
  card_id TEXT NOT NULL REFERENCES cards(id) ON DELETE CASCADE,
  source_revision INTEGER NOT NULL,                    -- N4：只有等于 cards.revision 才能画标注
  source_run_id TEXT REFERENCES analysis_runs(id) ON DELETE SET NULL,
  ordinal INTEGER NOT NULL,
  span_start INTEGER NOT NULL,
  span_end INTEGER NOT NULL,
  summary TEXT,
  tense TEXT NOT NULL CHECK (tense IN ('past','ongoing','planned','unknown')),
  self_project_hint TEXT NOT NULL DEFAULT 'none' CHECK (self_project_hint IN ('none','possible')),
  occurs_start_utc_ms INTEGER,
  occurs_end_utc_ms INTEGER,
  occurs_precision TEXT NOT NULL CHECK (occurs_precision IN
    ('minute','hour','part_of_day','day','week','month','year','unknown')),
  occurs_status TEXT NOT NULL CHECK (occurs_status IN ('resolved','ambiguous','unresolved','none')),
  occurs_source TEXT NOT NULL CHECK (occurs_source IN ('rule','user','default_input')),
  occurrence_date TEXT,
  planned_for_date TEXT,
  sort_utc_ms INTEGER NOT NULL,
  UNIQUE (card_id, ordinal),
  CHECK (span_end > span_start),
  CHECK (occurs_end_utc_ms IS NULL OR occurs_start_utc_ms IS NULL OR occurs_end_utc_ms >= occurs_start_utc_ms)
);
CREATE INDEX events_card ON events(card_id);
CREATE INDEX events_occurrence ON events(occurrence_date, sort_utc_ms);
CREATE INDEX events_planned ON events(planned_for_date) WHERE planned_for_date IS NOT NULL;

CREATE TABLE temporal_mentions (                       -- 08 §4–§5
  id TEXT PRIMARY KEY,
  event_key TEXT NOT NULL REFERENCES events(event_key) ON DELETE CASCADE,
  span_start INTEGER NOT NULL,
  span_end INTEGER NOT NULL,
  surface TEXT NOT NULL,
  role TEXT NOT NULL CHECK (role IN ('when','deadline','range_start','range_end','duration')),
  target TEXT NOT NULL CHECK (target IN ('event','milestone','other')),
  milestone_fact_key TEXT REFERENCES fact_identities(fact_key) ON DELETE CASCADE,
  CHECK (span_end > span_start),
  CHECK ((target = 'milestone') = (milestone_fact_key IS NOT NULL))
);
CREATE INDEX temporal_mentions_event ON temporal_mentions(event_key);

CREATE TABLE temporal_resolutions (
  mention_id TEXT PRIMARY KEY REFERENCES temporal_mentions(id) ON DELETE CASCADE,
  status TEXT NOT NULL CHECK (status IN ('resolved','ambiguous','unresolved')),
  spec_json TEXT,
  anchor_policy TEXT NOT NULL CHECK (anchor_policy IN ('record_date','input_instant','absolute')),
  anchor_date TEXT,                                    -- anchor_policy=record_date 时的锚点日（R-TIM-07）
  local_start TEXT, local_end TEXT,
  start_utc_ms INTEGER, end_utc_ms INTEGER,
  precision TEXT CHECK (precision IN ('minute','hour','part_of_day','day','week','month','year')),
  candidates_json TEXT,                                -- ambiguous 时 ≥2 个候选
  reason TEXT,
  rules_version TEXT NOT NULL,
  CHECK (status <> 'ambiguous' OR candidates_json IS NOT NULL),
  CHECK (status <> 'resolved' OR (start_utc_ms IS NOT NULL AND precision IS NOT NULL))
);

CREATE TABLE mentions (
  id TEXT PRIMARY KEY,
  event_key TEXT NOT NULL REFERENCES events(event_key) ON DELETE CASCADE,
  person_id TEXT REFERENCES people(id),
  pending_person_key TEXT,
  role TEXT NOT NULL CHECK (role IN ('participant','mentioned')),
  surface TEXT NOT NULL,
  descriptor TEXT,
  source TEXT NOT NULL CHECK (source IN ('ai','user')),
  selectors TEXT NOT NULL DEFAULT '[]',                 -- v1.6：合并行内所有对象的定位签名，排序后的 JSON 数组
  CHECK ((person_id IS NULL) <> (pending_person_key IS NULL))
);
CREATE UNIQUE INDEX mentions_event_person ON mentions(event_key, person_id) WHERE person_id IS NOT NULL;
CREATE UNIQUE INDEX mentions_event_pending ON mentions(event_key, pending_person_key) WHERE pending_person_key IS NOT NULL;
CREATE INDEX mentions_person ON mentions(person_id, role, event_key);

CREATE TABLE mention_spans (
  mention_id TEXT NOT NULL REFERENCES mentions(id) ON DELETE CASCADE,
  span_start INTEGER NOT NULL,
  span_end INTEGER NOT NULL,
  PRIMARY KEY (mention_id, span_start),
  CHECK (span_end > span_start)
);

CREATE TABLE milestones (
  fact_key TEXT PRIMARY KEY REFERENCES fact_identities(fact_key) ON DELETE CASCADE,
  title TEXT NOT NULL,
  at_start_utc_ms INTEGER, at_end_utc_ms INTEGER, at_precision TEXT, at_status TEXT,
  status TEXT NOT NULL CHECK (status IN ('candidate','confirmed')),   -- confirmed 来自 user_overrides（N5）
  source_event_key TEXT REFERENCES events(event_key) ON DELETE CASCADE
);
CREATE TABLE milestone_people (
  fact_key TEXT NOT NULL REFERENCES milestones(fact_key) ON DELETE CASCADE,
  person_id TEXT REFERENCES people(id),
  pending_person_key TEXT,
  CHECK ((person_id IS NULL) <> (pending_person_key IS NULL))
);
CREATE INDEX milestone_people_person ON milestone_people(person_id);
CREATE UNIQUE INDEX milestone_people_unique ON milestone_people(fact_key, IFNULL(person_id, pending_person_key));

CREATE TABLE relations (                               -- AI 关系（投影）；用户关系在 user_relations；页面统一读 effective_relations 视图
  fact_key TEXT PRIMARY KEY REFERENCES fact_identities(fact_key) ON DELETE CASCADE,
  a_person_id TEXT NOT NULL REFERENCES people(id),
  b_person_id TEXT NOT NULL REFERENCES people(id),
  kind TEXT NOT NULL,
  directed INTEGER NOT NULL CHECK (directed IN (0,1)),
  period TEXT NOT NULL CHECK (period IN ('current','past','unknown')),
  basis TEXT NOT NULL CHECK (basis IN ('explicit','inferred')),
  source_event_key TEXT NOT NULL REFERENCES events(event_key) ON DELETE CASCADE,
  CHECK (a_person_id <> b_person_id),
  CHECK (directed = 1 OR a_person_id < b_person_id)
);
CREATE INDEX relations_a ON relations(a_person_id);
CREATE INDEX relations_b ON relations(b_person_id);

CREATE TABLE candidate_relations (                     -- 有待确认人物参与的关系
  id TEXT PRIMARY KEY,
  fact_key TEXT NOT NULL REFERENCES fact_identities(fact_key) ON DELETE CASCADE,
  source_event_key TEXT NOT NULL REFERENCES events(event_key) ON DELETE CASCADE,
  a_ref TEXT NOT NULL,
  b_ref TEXT NOT NULL,
  kind TEXT NOT NULL,
  directed INTEGER NOT NULL CHECK (directed IN (0,1)),
  period TEXT NOT NULL,
  basis TEXT NOT NULL,
  CHECK (a_ref <> b_ref)
);

CREATE TABLE occasion_groups (
  id TEXT PRIMARY KEY,
  signature TEXT NOT NULL UNIQUE,
  record_date TEXT NOT NULL,
  model_p REAL,
  status TEXT NOT NULL CHECK (status IN ('suggested','confirmed'))
);
CREATE TABLE occasion_members (
  group_id TEXT NOT NULL REFERENCES occasion_groups(id) ON DELETE CASCADE,
  card_id TEXT NOT NULL REFERENCES cards(id) ON DELETE CASCADE,
  PRIMARY KEY (group_id, card_id)
);
CREATE INDEX occasion_members_card ON occasion_members(card_id);

CREATE TABLE thread_event_links (
  id TEXT PRIMARY KEY,
  thread_id TEXT NOT NULL REFERENCES threads(id),
  event_key TEXT NOT NULL REFERENCES events(event_key) ON DELETE CASCADE,
  state TEXT NOT NULL CHECK (state IN ('linked','possible','rejected')),
  via TEXT NOT NULL CHECK (via IN ('manual','alias','decision')),
  model_choice_p REAL, model_confidence REAL,
  kind_raw TEXT CHECK (kind_raw IN ('progress','mention','status_change','unrelated')),
  kind_p REAL, kind_confidence REAL,
  kind_effective TEXT NOT NULL DEFAULT 'mention' CHECK (kind_effective IN ('progress','mention')),
  is_key INTEGER NOT NULL DEFAULT 0 CHECK (is_key IN (0,1)),   -- 来自 user_overrides(thread_link)（N5）
  user_verified INTEGER NOT NULL DEFAULT 0 CHECK (user_verified IN (0,1)),
  UNIQUE (thread_id, event_key)
);
CREATE INDEX thread_event_links_event ON thread_event_links(event_key);
CREATE UNIQUE INDEX one_linked_thread ON thread_event_links(event_key) WHERE state = 'linked';

CREATE TABLE pending_confirmations (                   -- 打开状态由投影重建；处理结果永久保留
  id TEXT PRIMARY KEY,
  kind TEXT NOT NULL CHECK (kind IN
    ('new_person','person_choice','thread_link','thread_alias_choice','new_thread','occasion','status_change','checkin','time')),
  dedupe_key TEXT NOT NULL UNIQUE,
  card_id TEXT REFERENCES cards(id) ON DELETE CASCADE,
  card_revision INTEGER,
  generation INTEGER,
  thread_id TEXT REFERENCES threads(id),
  payload_json TEXT NOT NULL,
  state TEXT NOT NULL CHECK (state IN ('open','accepted','rejected','dismissed','expired')),
  created_utc_ms INTEGER NOT NULL,
  resolved_utc_ms INTEGER,
  CHECK ((state = 'open') = (resolved_utc_ms IS NULL))
);
CREATE INDEX pending_open ON pending_confirmations(state, created_utc_ms) WHERE state = 'open';

CREATE TABLE embeddings (
  owner_kind TEXT NOT NULL CHECK (owner_kind IN ('event','thread')),
  owner_id TEXT NOT NULL,
  model TEXT NOT NULL,
  dims INTEGER NOT NULL,
  vector BLOB NOT NULL,
  content_sha256 TEXT NOT NULL,
  PRIMARY KEY (owner_kind, owner_id, model)
);

CREATE TABLE day_summaries (
  logical_date TEXT PRIMARY KEY,
  items_json TEXT NOT NULL,
  source_hash TEXT NOT NULL,
  run_model TEXT,
  generated_utc_ms INTEGER NOT NULL
);

CREATE TABLE thread_suggestions (                      -- M2；簇与冷却细节见 06 §9
  id TEXT PRIMARY KEY,
  signature TEXT NOT NULL,
  title TEXT,
  member_event_keys_json TEXT NOT NULL,
  member_card_ids_json TEXT NOT NULL,
  centroid BLOB,
  state TEXT NOT NULL CHECK (state IN ('open','accepted','rejected')),
  created_utc_ms INTEGER NOT NULL
);

------------------------------------------------------------------ O 运行层
CREATE TABLE processing_jobs (
  id TEXT PRIMARY KEY,
  kind TEXT NOT NULL CHECK (kind IN
    ('analyze_card','resolve_threads','evaluate_status','day_summary','embed','suggest_threads','purge')),
  subject_id TEXT NOT NULL,
  target_revision INTEGER,
  generation INTEGER,
  config_hash TEXT,
  idempotency_key TEXT NOT NULL,
  state TEXT NOT NULL CHECK (state IN ('queued','running','retry_wait','waiting_dependency','done','dead','cancelled')),
  stage TEXT,
  run_id TEXT REFERENCES analysis_runs(id) ON DELETE SET NULL,
  attempt INTEGER NOT NULL DEFAULT 0,
  repair_used INTEGER NOT NULL DEFAULT 0,
  next_attempt_utc_ms INTEGER,
  lease_token TEXT,
  lease_until_utc_ms INTEGER,
  last_error_class TEXT,
  created_utc_ms INTEGER NOT NULL,
  finished_utc_ms INTEGER,
  -- running 时令牌与截止时间都必须有；其它状态两者都必须为空（06 §8.1，N13）
  CHECK ((state = 'running') = (lease_token IS NOT NULL)),
  CHECK ((state = 'running') = (lease_until_utc_ms IS NOT NULL))
);
CREATE UNIQUE INDEX jobs_active_key ON processing_jobs(idempotency_key)
  WHERE state IN ('queued','running','retry_wait','waiting_dependency');
CREATE UNIQUE INDEX jobs_one_run ON processing_jobs(run_id) WHERE run_id IS NOT NULL;   -- 一个 run 只属于一个任务（06 §8.1）
CREATE INDEX processing_jobs_due ON processing_jobs(state, next_attempt_utc_ms, created_utc_ms);

CREATE TABLE quota_reservations (                      -- N8：按请求预占
  request_id TEXT PRIMARY KEY,
  billing_day TEXT NOT NULL,                           -- 预占时的本地自然日（不是记录归属日）
  service TEXT NOT NULL CHECK (service IN ('chat','decision','embed')),
  units INTEGER NOT NULL CHECK (units > 0),            -- chat/decision = 1 次请求；embed = 文本条数
  state TEXT NOT NULL CHECK (state IN ('reserved','used','released')),
  job_id TEXT,
  created_utc_ms INTEGER NOT NULL,
  settled_utc_ms INTEGER
);
CREATE INDEX quota_day ON quota_reservations(billing_day, service, state);

CREATE TABLE api_calls (
  id TEXT PRIMARY KEY,
  request_id TEXT REFERENCES quota_reservations(request_id),
  run_id TEXT REFERENCES analysis_runs(id) ON DELETE SET NULL,
  job_id TEXT,
  service TEXT NOT NULL,
  model TEXT,
  http_status INTEGER,
  error_class TEXT,
  duration_ms INTEGER,
  input_tokens INTEGER,
  output_tokens INTEGER,
  attempt INTEGER,
  at_utc_ms INTEGER NOT NULL
);
CREATE INDEX api_calls_service ON api_calls(service, at_utc_ms);

CREATE TABLE merge_log (                               -- N10：人物合并记录，支持拆出
  id TEXT PRIMARY KEY,
  from_person_id TEXT NOT NULL REFERENCES people(id),
  into_person_id TEXT NOT NULL REFERENCES people(id),
  changes_json TEXT NOT NULL,
  merged_utc_ms INTEGER NOT NULL,
  undone_utc_ms INTEGER
);

------------------------------------------------------------------ 视图
-- N11：页面读取关系的唯一入口。AI 关系在投影时已应用 delete 覆盖与拒绝规则；
-- 这里再排除被用户关系替代的 AI 关系，并合并有效的用户关系。
CREATE VIEW effective_relations AS
  SELECT ur.relation_key AS relation_key, ur.a_person_id, ur.b_person_id, ur.kind, ur.directed, ur.period,
         ur.valid_from, ur.valid_to, ur.label, 'user' AS basis, NULL AS source_event_key
    FROM user_relations ur
   WHERE ur.state = 'active'
  UNION ALL
  SELECT r.fact_key, r.a_person_id, r.b_person_id, r.kind, r.directed, r.period,
         NULL, NULL, NULL, r.basis, r.source_event_key
    FROM relations r
    JOIN events e ON e.event_key = r.source_event_key
    JOIN cards c ON c.id = e.card_id AND c.deleted_utc_ms IS NULL
   WHERE NOT EXISTS (SELECT 1 FROM user_relations u
                      WHERE u.replaces_fact_key = r.fact_key AND u.state = 'active');
