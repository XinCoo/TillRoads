// 本地 SQLite 的表结构与建表脚本（本地优先架构 R1）。
//
// 字段与索引严格对齐 docs/local-first-design.md 的 §2.1 通用约定 / §2.3 逐表字段：
//   T1 exam_profiles      ← 设计 §2.3 T1
//   T2 subjects           ← 设计 §2.3 T2
//   T3 knowledge_nodes    ← 设计 §2.3 T3
//   T4 defect_tickets     ← 设计 §2.3 T4（精简：不落 actions jsonb /
//                            verification_state / JOIN 展示字段 / deleted_at）
//   T5 actions            ← 设计 §2.3 T5（云端表名 actions，非 defect_actions）
//   T6 verifications      ← 设计 §2.3 T6
//   T8 mock_exams         ← 设计 §2.3 T8
//   T9 review_cycles      ← 设计 §2.3 T9
//   T10 pending_operations← 设计 §2.3 T10
//   T11 sync_state        ← **R1 改为 local_meta（key/value）**，见下
//
// 与设计文档的两处有意偏差（都记在文档末尾的「R1 实现记录」里）：
//   ① 不建 T7 questions_cache —— 任务书拍板「R1 不建，R5 按报告页实际需要再定」。
//   ② T11 sync_state（每资源一行的水位表）改为 local_meta（通用 key/value）：
//      任务书 B2 明确要求 local_meta 存 token_fingerprint / last_sync_at / schema_version。
//      单用户单设备场景下，同步水位一共就 6 个资源 × 5 个字段，用 key/value 表达
//      （`sync.<resource>.<field>`）省一张表、少一套 DAO，语义不损失。
//      代价：无法用 SQL 直接汇总「哪些资源还没拉过」，R3 里用一次 LIKE 查询即可。
//
// 命名约定（与设计 §2.1 一致）：
//   · 同步元数据三列 `local_id`(PK) / `server_id`(UNIQUE NULL) / `sync_state`(INT)
//     只加在「可能离线创建」的表上；纯目录表与纯云端表用 server_id 直接当主键。
//   · 时间一律 TEXT（ISO 8601 UTC），日期用 `YYYY-MM-DD`。
//   · 布尔一律 INTEGER 0/1（SQLite 没有 bool）。
//   · 枚举一律 TEXT，取值与 schema.sql 的 enum 逐字一致。

/// 本地库 schema 版本。改表结构必须 +1 并在 [LocalSchema.onUpgrade] 里加迁移。
const int kLocalSchemaVersion = 9;

/// 建表语句：顺序即执行顺序（无外键约束，故顺序只影响可读性）。
///
/// 为什么**不**声明 `FOREIGN KEY`：
///   本地表是「云端表的投影 + 待发送队列」，父子行的到达顺序由同步过程决定
///   （例如离线建的单会先有 defect_tickets 行、服务端回填 server_id 后才补齐子表）。
///   硬外键会让「先落父后落子」的中间态直接写失败，而 SQLite 又无法在不重建表的前提下
///   临时关掉约束。一致性改由 DAO 层与 R3 的对账保证（设计 §3.5 / §3.6 的 6 条不变量）。
const List<String> _kBaseSchemaStatements = <String>[
  // ── T11 local_meta ────────────────────────────────────────────────────────
  // 通用 key/value：token_fingerprint / schema_version / sync.<resource>.<field>
  // 为什么用 TEXT 存所有值：只有少数几个键需要被解析，统一 TEXT 省掉类型分支；
  // 需要数字时由 DAO 侧 `int.tryParse` 兜底。
  '''
CREATE TABLE local_meta (
  key        TEXT PRIMARY KEY,
  value      TEXT,
  updated_at TEXT NOT NULL
)''',

  // ── T1 exam_profiles ──────────────────────────────────────────────────────
  // 设计 §2.3 T1。deleted_at 不落本地（服务端软删 = 本地删行）。
  '''
CREATE TABLE exam_profiles (
  local_id       TEXT PRIMARY KEY,
  server_id      TEXT,
  sync_state     INTEGER NOT NULL DEFAULT 0,
  user_id        TEXT NOT NULL,
  exam_type      TEXT,
  target_label   TEXT,
  target_score   REAL,
  subject_target TEXT,
  exam_date      TEXT,
  daily_minutes  INTEGER,
  source_scope   TEXT,
  baseline       TEXT,
  status         TEXT,
  created_at     TEXT,
  updated_at     TEXT,
  version        INTEGER NOT NULL DEFAULT 1
)''',

  // ── T2 subjects ───────────────────────────────────────────────────────────
  // 设计 §2.3 T2：纯目录表，永不在本地创建 → exam_profile_id 直接存云端 id。
  '''
CREATE TABLE subjects (
  local_id        TEXT PRIMARY KEY,
  server_id       TEXT,
  sync_state      INTEGER NOT NULL DEFAULT 0,
  exam_profile_id TEXT NOT NULL,
  name            TEXT NOT NULL,
  kind            TEXT,
  layer_template_id TEXT,
  created_at      TEXT,
  updated_at      TEXT,
  version         INTEGER NOT NULL DEFAULT 1
)''',

  // ── T3 knowledge_nodes ────────────────────────────────────────────────────
  // 设计 §2.3 T3：纯目录表，parent_id 自关联（存云端 id）。
  '''
CREATE TABLE knowledge_nodes (
  local_id        TEXT PRIMARY KEY,
  server_id       TEXT,
  sync_state      INTEGER NOT NULL DEFAULT 0,
  subject_id      TEXT NOT NULL,
  title           TEXT NOT NULL,
  parent_id       TEXT,
  freq_tag        TEXT,
  weight_to_target REAL NOT NULL DEFAULT 0,
  created_at      TEXT,
  updated_at      TEXT,
  version         INTEGER NOT NULL DEFAULT 1
)''',

  // ── T4 defect_tickets ─────────────────────────────────────────────────────
  // 设计 §2.3 T4。比云端少 4 类列（见文件头注释）：
  //   · actions jsonb          → 子表 actions
  //   · verification_state     → 子表 verifications
  //   · JOIN 展示字段          → 本地 JOIN knowledge_nodes/subjects
  //   · deleted_at             → 软删即删行
  // error_layer / error_cause 允许 NULL：DRAFT 态允许未归因（schema P0-3 同语义）。
  '''
CREATE TABLE defect_tickets (
  local_id          TEXT PRIMARY KEY,
  server_id         TEXT,
  sync_state        INTEGER NOT NULL DEFAULT 0,
  user_id           TEXT NOT NULL,
  exam_profile_id   TEXT,
  knowledge_node_id TEXT,
  question_id       TEXT,
  -- v5 第二轮：缺陷单本地化。question_local_id 指向本地 questions.local_id，
  -- 与旧 question_id（云端 server_id）并存；读取优先本地 id，为空回落旧列。
  question_local_id       TEXT,
  -- 题目快照（Q2）：建单时把题面写进缺陷单，脱题后仍能显示。
  stem_snapshot           TEXT,
  options_snapshot        TEXT,
  answer_snapshot         TEXT,
  question_type_snapshot  TEXT,
  q_type            TEXT,
  error_layer       TEXT,
  error_cause       TEXT,
  -- v2 新增：自定义错因（C3）。云端 defect_tickets.custom_reason（varchar(60)）。
  -- 只在错因层级选了「自定义」时才有值；其余情况为 NULL。
  custom_reason     TEXT,
  priority          TEXT,
  status            TEXT NOT NULL DEFAULT 'DRAFT',
  verification_round INTEGER NOT NULL DEFAULT 1,
  reopen_count      INTEGER NOT NULL DEFAULT 0,
  reopen_reason     TEXT,
  closed_at         TEXT,
  created_at        TEXT,
  updated_at        TEXT,
  version           INTEGER NOT NULL DEFAULT 1
)''',

  // ── T5 actions ────────────────────────────────────────────────────────────
  // 设计 §2.3 T5。外键指向 defect_tickets.local_id（不是 server_id），
  // 这样离线建单时子行无需等云端回填。
  '''
CREATE TABLE actions (
  local_id               TEXT PRIMARY KEY,
  server_id              TEXT,
  sync_state             INTEGER NOT NULL DEFAULT 0,
  defect_ticket_local_id TEXT NOT NULL,
  content                TEXT NOT NULL,
  done                   INTEGER NOT NULL DEFAULT 0,
  due                    TEXT,
  created_at             TEXT,
  updated_at             TEXT,
  version                INTEGER NOT NULL DEFAULT 1
)''',

  // ── T6 verifications ──────────────────────────────────────────────────────
  // 设计 §2.3 T6。round 参与唯一索引，与云端 idx_ver_dt_stage 同构。
  '''
CREATE TABLE verifications (
  local_id               TEXT PRIMARY KEY,
  server_id              TEXT,
  sync_state             INTEGER NOT NULL DEFAULT 0,
  defect_ticket_local_id TEXT NOT NULL,
  stage                  TEXT NOT NULL,
  round                  INTEGER NOT NULL DEFAULT 1,
  verify_type            TEXT,
  question_id            TEXT,
  result                 TEXT NOT NULL DEFAULT 'pending',
  evidence               TEXT,
  verified_at            TEXT,
  created_at             TEXT,
  version                INTEGER NOT NULL DEFAULT 1
)''',

  // ── T8 mock_exams ─────────────────────────────────────────────────────────
  // 设计 §2.3 T8。卷子永远在云端创建 → server_id 当主键，无 local_id。
  // questions 存的是「条目」JSON（question_id/attempt_id/is_correct/duration_ms），
  // 不是题面（R1 不建 questions_cache，题面不入库）。
  '''
CREATE TABLE mock_exams (
  server_id          TEXT PRIMARY KEY,
  sync_state         INTEGER NOT NULL DEFAULT 0,
  exam_profile_id    TEXT,
  mode               TEXT,
  duration_limit_ms  INTEGER,
  questions          TEXT,
  report             TEXT,
  submitted_at       TEXT,
  created_at         TEXT,
  updated_at         TEXT,
  version            INTEGER NOT NULL DEFAULT 1
)''',

  // ── T9 review_cycles ──────────────────────────────────────────────────────
  // 设计 §2.3 T9。复盘在云端生成 → server_id 当主键，无 local_id。
  '''
CREATE TABLE review_cycles (
  server_id   TEXT PRIMARY KEY,
  sync_state  INTEGER NOT NULL DEFAULT 0,
  user_id     TEXT,
  cycle_type  TEXT,
  period      TEXT,
  metrics     TEXT,
  completed   INTEGER NOT NULL DEFAULT 0,
  created_at  TEXT,
  updated_at  TEXT,
  version     INTEGER NOT NULL DEFAULT 1
)''',

  // ── T10 pending_operations ────────────────────────────────────────────────
  // 设计 §2.3 T10 + 任务书 B2 的字段名。R1 只建表与 CRUD，**不实现推送**（R4）。
  //   · op_id AUTOINCREMENT 保证单调递增 = 全局发送顺序（设计 §3.6 不变量 1）
  //   · path_template 存占位符形式，推送时用 server_id 替换（设计 §3.2 关键点 2）
  //   · base_version 可 NULL：POST 建单时服务端不收版本
  //   · status: 0=pending 1=inflight 2=failed_retryable 3=conflict 4=dead
  '''
CREATE TABLE pending_operations (
  op_id           INTEGER PRIMARY KEY AUTOINCREMENT,
  entity_type     TEXT NOT NULL,
  entity_local_id TEXT NOT NULL,
  operation       TEXT NOT NULL,
  path_template   TEXT NOT NULL,
  payload         TEXT NOT NULL DEFAULT '{}',
  base_version    INTEGER,
  status          INTEGER NOT NULL DEFAULT 0,
  retry_count     INTEGER NOT NULL DEFAULT 0,
  next_retry_at   TEXT,
  last_error      TEXT,
  created_at      TEXT NOT NULL
)''',

  // ── 索引 ──────────────────────────────────────────────────────────────────
  // 全部来自设计 §2.3 各表的「索引」小节。唯一索引都带 WHERE server_id IS NOT NULL：
  //   SQLite 的 UNIQUE 允许多个 NULL，显式声明意图更清楚，也避免未来换成
  //   `CREATE UNIQUE INDEX ... WHERE` 时行为突变。

  // T1
  'CREATE UNIQUE INDEX IF NOT EXISTS ux_ep_server ON exam_profiles(server_id) WHERE server_id IS NOT NULL',
  'CREATE INDEX IF NOT EXISTS idx_ep_user ON exam_profiles(user_id, status)',

  // T2
  'CREATE UNIQUE INDEX IF NOT EXISTS uq_sub_server ON subjects(server_id) WHERE server_id IS NOT NULL',
  'CREATE INDEX IF NOT EXISTS idx_sub_ep ON subjects(exam_profile_id)',

  // T3
  'CREATE UNIQUE INDEX IF NOT EXISTS uq_kn_server ON knowledge_nodes(server_id) WHERE server_id IS NOT NULL',
  'CREATE INDEX IF NOT EXISTS idx_kn_subject ON knowledge_nodes(subject_id)',
  'CREATE INDEX IF NOT EXISTS idx_kn_parent ON knowledge_nodes(parent_id)',

  // T4 —— idx_dt_created 的列顺序必须与服务端 `ORDER BY dt.created_at ASC, dt.id ASC` 一致，
  // 否则列表顺序会在接页面后跳变（设计 §2.3 T4 的说明）。
  'CREATE UNIQUE INDEX IF NOT EXISTS ux_dt_server ON defect_tickets(server_id) WHERE server_id IS NOT NULL',
  'CREATE INDEX IF NOT EXISTS idx_dt_user_status ON defect_tickets(user_id, status)',
  'CREATE INDEX IF NOT EXISTS idx_dt_created ON defect_tickets(created_at ASC, local_id ASC)',
  'CREATE INDEX IF NOT EXISTS idx_dt_node ON defect_tickets(knowledge_node_id)',
  'CREATE INDEX IF NOT EXISTS idx_dt_sync ON defect_tickets(sync_state)',
  // v5：删题级联删缺陷单要按本地题 id 反查（Q3）。
  'CREATE INDEX IF NOT EXISTS idx_dt_question_local ON defect_tickets(question_local_id)',

  // T5
  'CREATE UNIQUE INDEX IF NOT EXISTS uq_act_server ON actions(server_id) WHERE server_id IS NOT NULL',
  'CREATE INDEX IF NOT EXISTS idx_act_ticket ON actions(defect_ticket_local_id)',

  // T6 —— 与云端 idx_ver_dt_stage 同构：同单同阶段同轮次只能有一条
  'CREATE UNIQUE INDEX IF NOT EXISTS uq_ver_server ON verifications(server_id) WHERE server_id IS NOT NULL',
  'CREATE UNIQUE INDEX IF NOT EXISTS ux_ver_ticket_stage_round ON verifications(defect_ticket_local_id, stage, round)',
  'CREATE INDEX IF NOT EXISTS idx_ver_ticket ON verifications(defect_ticket_local_id)',

  // T8
  'CREATE INDEX IF NOT EXISTS idx_me_profile ON mock_exams(exam_profile_id, created_at DESC)',

  // T9 —— 对齐云端 idx_rc_user(user_id, cycle_type, period)
  'CREATE UNIQUE INDEX IF NOT EXISTS uq_rc_user_type_period ON review_cycles(user_id, cycle_type, period)',
  'CREATE INDEX IF NOT EXISTS idx_rc_period ON review_cycles(period DESC)',

  // T10 —— 出队查询是「按 status + next_retry_at 取最早一条」
  'CREATE INDEX IF NOT EXISTS idx_po_status_next ON pending_operations(status, next_retry_at)',
  'CREATE INDEX IF NOT EXISTS idx_po_entity ON pending_operations(entity_type, entity_local_id, op_id)',
];

/// v3 新增：T7 `questions`（本地题库，任务书 A1/A2）。
///
/// 为什么本地要有 questions 而它**不**在 `LocalDaos.all` 里：
///   它是「本地题库的主数据」，不是云端某张表的投影缓存——`clearLocalCache`
///   不能把它一起抹掉（否则用户离线导入的题会随一次「清缓存」消失）。
///   详见 `dao/table_daos.dart` 的 `LocalDaos.questions` 注释。
///
/// 字段对齐 `server/db/schema.sql` 的 questions，差异只有三处：
///   · 去掉 jsonb 强类型：options / tags / generation_meta 存 JSON **TEXT**；
///   · 新增 `is_official`：官方题（云端公共题库推下来的）与私有题共表，
///     练习抽题要按它区分「我的题 / 官方题」（见 local_practice.dart）；
///   · 保留 `deleted_at`：题目可被软删，但历史卷子/报告仍引用它的 local_id。
///   · v7 新增 `mastery`：掌握度三态（NULL=未标记 / 1=已掌握 / 0=未掌握），
///     与云端 `PATCH /questions/:id/mastery` 的 `{mastered: bool}` 对齐；
///     本地用可空 INTEGER 一次表达三态，不必另建 question_mastery 表。
const List<String> kLocalQuestionsSchemaStatements = <String>[
  '''
CREATE TABLE IF NOT EXISTS questions (
  local_id          TEXT PRIMARY KEY,
  server_id         TEXT,
  sync_state        INTEGER NOT NULL DEFAULT 0,
  user_id           TEXT NOT NULL,
  subject_id        TEXT,
  knowledge_node_id TEXT,
  batch_id          TEXT,
  import_filename   TEXT,
  type              TEXT NOT NULL,
  stem              TEXT NOT NULL,
  options           TEXT,
  answer            TEXT,
  analysis          TEXT,
  formula_text      TEXT,
  difficulty        TEXT,
  mastery           INTEGER,
  tags              TEXT,
  is_subjective     INTEGER NOT NULL DEFAULT 0,
  is_official       INTEGER NOT NULL DEFAULT 0,
  content_hash      TEXT NOT NULL,
  generation_meta   TEXT,
  answer_spec       TEXT,
  created_at        TEXT NOT NULL,
  updated_at        TEXT NOT NULL,
  deleted_at        TEXT,
  version           INTEGER NOT NULL DEFAULT 1
)''',
  // 题库页按「用户 + 新建在前」翻页（对齐云端 ORDER BY created_at DESC, id DESC）。
  'CREATE INDEX IF NOT EXISTS idx_local_q_user ON questions(user_id, created_at DESC)',
  // 导入查重：同一用户下 content_hash 相同即「内容完全相同」（local_import.dart）。
  'CREATE INDEX IF NOT EXISTS idx_local_q_hash ON questions(content_hash, user_id)',
  'CREATE INDEX IF NOT EXISTS idx_local_q_subject ON questions(subject_id)',
  'CREATE INDEX IF NOT EXISTS idx_local_q_node ON questions(knowledge_node_id)',
  'CREATE INDEX IF NOT EXISTS idx_local_q_batch ON questions(batch_id)',
  // 部分索引：官方题只是全库的一小部分，抽题时不该扫全表。
  'CREATE INDEX IF NOT EXISTS idx_local_q_official ON questions(is_official) WHERE is_official = 1',
];

/// v4 新增：本地模考三表（任务书 D1）。
///
/// 为什么模考要「本地建卷」而不是等云端：
///   模考的价值是「离线也能模考」。组卷只依赖本地题库（`questions`），
///   交卷判分也只需本地答案，所以整条链路不联网也能走完；云端只负责
///   「推送卷子与报告」（D4）。
///
/// 三张表的分工：
///   · `mock_exam_local`     —— 卷子的元数据（主键 local_id，server_id 可空）；
///   · `mock_exam_questions` —— 卷内每题的**题面快照**（含 options/answer），
///     因为题目在组卷后可能被编辑或软删，已交卷的报告必须永远复现当时的题面；
///   · `mock_reports`        —— 交卷时算出的报告 JSON（与 `server/mock_report.mjs`
///     的口径逐字对齐，见 local_mock.dart）。
///
/// 与 T8 `mock_exams` 的区别：那张表是「云端的卷子投影」（主键 server_id），
/// 本地建的卷在推送成功前根本没有 server_id，所以必须另起一张 local 表。
const List<String> kLocalMockSchemaStatements = <String>[
  '''
CREATE TABLE IF NOT EXISTS mock_exam_local (
  local_id           TEXT PRIMARY KEY,
  server_id          TEXT,
  sync_state         INTEGER NOT NULL DEFAULT 0,
  exam_profile_id    TEXT,
  mode               TEXT NOT NULL,
  subject_id         TEXT,
  knowledge_node_id  TEXT,
  duration_limit_ms  INTEGER,
  status             TEXT NOT NULL,
  started_at         TEXT,
  submitted_at       TEXT,
  created_at         TEXT,
  updated_at         TEXT,
  version            INTEGER NOT NULL DEFAULT 1
)''',
  // 题面快照。`user_answer` / `is_correct` / `duration_ms` / `self_judged`
  // 必须可空：未答题时它们没有值，`is_correct` 还要能表达「待判分」三态。
  '''
CREATE TABLE IF NOT EXISTS mock_exam_questions (
  local_id            TEXT PRIMARY KEY,
  mock_exam_local_id  TEXT NOT NULL,
  seq                 INTEGER NOT NULL,
  question_local_id   TEXT,
  question_server_id  TEXT,
  stem                TEXT NOT NULL,
  type                TEXT NOT NULL,
  options             TEXT,
  answer              TEXT,
  analysis            TEXT,
  is_subjective       INTEGER NOT NULL DEFAULT 0,
  user_answer         TEXT,
  is_correct          INTEGER,
  duration_ms         INTEGER,
  self_judged         INTEGER
)''',
  // 一份卷一份报告：主键就是卷 id，重复生成用 INSERT OR REPLACE 覆盖。
  '''
CREATE TABLE IF NOT EXISTS mock_reports (
  mock_exam_local_id TEXT PRIMARY KEY,
  report             TEXT NOT NULL,
  created_at         TEXT,
  updated_at         TEXT
)''',
  // 模考列表：按考点档案 + 新的在前（对齐 listLocalMockExamsAsApi 的 ORDER BY）。
  'CREATE INDEX IF NOT EXISTS idx_local_me_profile ON mock_exam_local(exam_profile_id, created_at DESC)',
  // 答题页按卷取题、并按 seq 还原题序。
  'CREATE INDEX IF NOT EXISTS idx_local_meq_exam ON mock_exam_questions(mock_exam_local_id, seq)',
  // 按题反查「这道题被哪些卷用过」（报告页/缺陷关联与将来的推题都要）。
  'CREATE INDEX IF NOT EXISTS idx_local_meq_q ON mock_exam_questions(question_local_id)',
];

/// v6 新增：缺陷单 ↔ 题目 多对多关联表（第二轮补漏）。
///
/// 第二轮本地化时缺陷单只靠 `defect_tickets.question_local_id` 与题目 1:1 关联；
/// 云端 `defect_questions` 本就是一对多（带 sort），本表把该能力补回本地。
/// 加本地表不加外键：删题/删单的级联由 `defect_cascade.dart` 显式执行。
const List<String> kLocalDefectQuestionsSchemaStatements = <String>[
  '''
CREATE TABLE IF NOT EXISTS defect_questions (
  local_id                TEXT PRIMARY KEY,
  defect_ticket_local_id  TEXT NOT NULL,
  question_local_id       TEXT NOT NULL,
  sort                    INTEGER NOT NULL DEFAULT 0,
  created_at              TEXT NOT NULL,
  updated_at              TEXT NOT NULL,
  version                 INTEGER NOT NULL DEFAULT 1
)''',
  'CREATE UNIQUE INDEX IF NOT EXISTS ux_dq_ticket_question ON defect_questions(defect_ticket_local_id, question_local_id)',
  'CREATE INDEX IF NOT EXISTS idx_dq_ticket ON defect_questions(defect_ticket_local_id, sort)',
  'CREATE INDEX IF NOT EXISTS idx_dq_question ON defect_questions(question_local_id)',
];

/// v7 新增：练习会话归组 `practice_sessions` 与逐题作答 `attempts`（阶段2a）。
///
/// 全新库口径：所有低于 v7 的本地库在 onUpgrade 里一次性 DROP 全表重建，
/// 因此这两张表**只在 CREATE TABLE 里声明**，不写 ALTER 补列分支。
/// 此后（v7 → v8+）恢复常规增量迁移。
///
/// 字段形状来源：
///   · `practice_sessions` ← `PracticeSessionSummary` / `PracticeSubmitResult`
///     （lib/api/practice_api.dart）：id, subject_id, knowledge_node_id, source,
///     total, correct, wrong, unjudged, accuracy, created_at；
///   · `attempts` ← server/schema.sql 的 attempts + 本地归组列 session_id：
///     question_id, user_id, is_correct, duration_ms, answer_text,
///     mock_exam_id, session_id, created_at。
///   云端 attempts 表本身**没有** session_id，本地加它纯粹为了把一次练习的
///   逐题作答归组（云端靠 practice-sessions 详情接口返回，本地无网络依赖）。
const List<String> kLocalPracticeSchemaStatements = <String>[
  '''
CREATE TABLE IF NOT EXISTS practice_sessions (
  local_id           TEXT PRIMARY KEY,
  server_id          TEXT,
  sync_state         INTEGER NOT NULL DEFAULT 0,
  user_id            TEXT NOT NULL,
  subject_id         TEXT,
  knowledge_node_id  TEXT,
  source             TEXT,
  total              INTEGER NOT NULL DEFAULT 0,
  correct            INTEGER NOT NULL DEFAULT 0,
  wrong              INTEGER NOT NULL DEFAULT 0,
  unjudged           INTEGER NOT NULL DEFAULT 0,
  accuracy           REAL,
  created_at         TEXT,
  updated_at         TEXT,
  version            INTEGER NOT NULL DEFAULT 1
)''',
  '''
CREATE TABLE IF NOT EXISTS attempts (
  local_id      TEXT PRIMARY KEY,
  server_id     TEXT,
  sync_state    INTEGER NOT NULL DEFAULT 0,
  question_id   TEXT NOT NULL,
  user_id       TEXT NOT NULL,
  session_id    TEXT,
  is_correct    INTEGER,
  duration_ms   INTEGER,
  answer_text   TEXT,
  mock_exam_id  TEXT,
  grade_meta    TEXT,
  created_at    TEXT,
  updated_at    TEXT,
  version       INTEGER NOT NULL DEFAULT 1
)''',
  // 阶段3 接云同步时按 server_id upsert；唯一索引带 WHERE 保留离线 NULL 行。
  'CREATE UNIQUE INDEX IF NOT EXISTS uq_ps_server ON practice_sessions(server_id) WHERE server_id IS NOT NULL',
  'CREATE INDEX IF NOT EXISTS idx_ps_user ON practice_sessions(user_id, created_at DESC)',
  'CREATE UNIQUE INDEX IF NOT EXISTS uq_attempt_server ON attempts(server_id) WHERE server_id IS NOT NULL',
  // 任务点名的 user_id 索引：按用户列作答/统计走它。
  'CREATE INDEX IF NOT EXISTS idx_attempt_user ON attempts(user_id, created_at DESC)',
  'CREATE INDEX IF NOT EXISTS idx_attempt_q ON attempts(question_id)',
  'CREATE INDEX IF NOT EXISTS idx_attempt_session ON attempts(session_id)',
];

/// 全量建库脚本：`onCreate` 一次跑完（v1/v2 基线 + v3 questions + v4 模考）。
///
/// 为什么保留 `kLocalSchemaStatements` 这个名字：`local_db.dart` 的 onCreate
/// 与若干测试都按它取「全量」，改名会牵动调用点；把新表按版本追加在后面，
/// 「全量」的语义才成立（新装用户一次建出 14 张表）。
const List<String> kLocalSchemaStatements = <String>[
  ..._kBaseSchemaStatements,
  ...kLocalQuestionsSchemaStatements,
  ...kLocalMockSchemaStatements,
  ...kLocalDefectQuestionsSchemaStatements,
  ...kLocalPracticeSchemaStatements,
];
/// `CREATE TABLE` 的表名清单：供测试断言「15 张表都在」，也供 [LocalDb] 的自检日志用。
const List<String> kLocalTableNames = <String>[
  'local_meta',
  'exam_profiles',
  'subjects',
  'knowledge_nodes',
  'defect_tickets',
  'actions',
  'verifications',
  'mock_exams',
  'review_cycles',
  'pending_operations',
  // v3
  'questions',
  // v4
  'mock_exam_local',
  'mock_exam_questions',
  'mock_reports',
  'defect_questions',
  // v7（全新口径）
  'practice_sessions',
  'attempts',
];

/// 索引名清单：供测试断言索引数量与命名。
const List<String> kLocalIndexNames = <String>[
  'ux_ep_server',
  'idx_ep_user',
  'uq_sub_server',
  'idx_sub_ep',
  'uq_kn_server',
  'idx_kn_subject',
  'idx_kn_parent',
  'ux_dt_server',
  'idx_dt_user_status',
  'idx_dt_created',
  'idx_dt_node',
  'idx_dt_sync',
  // v5
  'idx_dt_question_local',
  'uq_act_server',
  'idx_act_ticket',
  'uq_ver_server',
  'ux_ver_ticket_stage_round',
  'idx_ver_ticket',
  'idx_me_profile',
  'uq_rc_user_type_period',
  'idx_rc_period',
  'idx_po_status_next',
  'idx_po_entity',
  // v3 questions
  'idx_local_q_user',
  'idx_local_q_hash',
  'idx_local_q_subject',
  'idx_local_q_node',
  'idx_local_q_batch',
  'idx_local_q_official',
  // v4 本地模考
  'idx_local_me_profile',
  'idx_local_meq_exam',
  'idx_local_meq_q',
  // v6 缺陷单 ↔ 题目 多对多
  'ux_dq_ticket_question',
  'idx_dq_ticket',
  'idx_dq_question',
  // v7 练习会话 / 逐题作答
  'uq_ps_server',
  'idx_ps_user',
  'uq_attempt_server',
  'idx_attempt_user',
  'idx_attempt_q',
  'idx_attempt_session',
];
