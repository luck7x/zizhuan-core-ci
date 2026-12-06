// 合成数据：覆盖外键链、中文/emoji/换行、运行中的任务。sampleSql 是当前结构；legacySampleSql 给旧版本库（v1–v17 的 cards 还有必填的 analysis_state）。
const sampleSql = '''
INSERT INTO cards(id,content,input_utc_ms,input_tz,input_offset_min,record_date,day_boundary_min,created_utc_ms,updated_utc_ms)
  VALUES ('c1','晚上跟小张吃饭',1763200000000,'Asia/Shanghai',480,'2026-11-14',240,1,1),
         ('c2','明早跑一遍参数',1763200001000,'Asia/Shanghai',480,'2026-11-14',240,2,2),
         ('c3','"引号"与 emoji 🍜 与换行
第二行',1763200002000,'Asia/Shanghai',480,'2026-11-15',240,3,3);
INSERT INTO card_revisions VALUES ('c1',1,'晚上跟小张吃饭',1763200000000,'Asia/Shanghai',480,1);
INSERT INTO people(id,display_name,palette_id,is_self,confirmed_utc_ms) VALUES ('p0','我',0,1,1),('p1','小张',3,0,1);
INSERT INTO command_log(id,kind,card_id,args_json,created_utc_ms) VALUES ('cmd1','editCard','c1','{"text":"晚上跟小张吃饭"}',1);
INSERT INTO person_aliases(id,person_id,alias,alias_norm,source,origin_command_id,created_utc_ms) VALUES ('a1','p1','张哥','张哥','user','cmd1',1);
INSERT INTO processing_jobs(id,kind,subject_id,idempotency_key,state,lease_token,lease_until_utc_ms,created_utc_ms)
  VALUES ('j1','analyze_card','c3','analyze:c3:1','running','tok',9,3);
INSERT INTO drafts VALUES ('main','写到一半',NULL,1,5);
''';

const legacySampleSql = '''
INSERT INTO cards(id,content,input_utc_ms,input_tz,input_offset_min,record_date,day_boundary_min,analysis_state,created_utc_ms,updated_utc_ms)
  VALUES ('c1','晚上跟小张吃饭',1763200000000,'Asia/Shanghai',480,'2026-11-14',240,'done',1,1),
         ('c2','明早跑一遍参数',1763200001000,'Asia/Shanghai',480,'2026-11-14',240,'queued',2,2),
         ('c3','"引号"与 emoji 🍜 与换行
第二行',1763200002000,'Asia/Shanghai',480,'2026-11-15',240,'running',3,3);
INSERT INTO card_revisions VALUES ('c1',1,'晚上跟小张吃饭',1763200000000,'Asia/Shanghai',480,1);
INSERT INTO people(id,display_name,palette_id,is_self,confirmed_utc_ms) VALUES ('p0','我',0,1,1),('p1','小张',3,0,1);
INSERT INTO command_log(id,kind,card_id,args_json,created_utc_ms) VALUES ('cmd1','editCard','c1','{"text":"晚上跟小张吃饭"}',1);
INSERT INTO person_aliases(id,person_id,alias,alias_norm,source,origin_command_id,created_utc_ms) VALUES ('a1','p1','张哥','张哥','user','cmd1',1);
INSERT INTO processing_jobs(id,kind,subject_id,idempotency_key,state,lease_token,lease_until_utc_ms,created_utc_ms)
  VALUES ('j1','analyze_card','c3','analyze:c3:1','running','tok',9,3);
INSERT INTO drafts VALUES ('main','写到一半',NULL,1,5);
''';
