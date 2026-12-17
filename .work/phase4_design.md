# 阶段4 设计：多账号分库隔离 + .tillroad 完整迁移通道

## 约束
- 不改云端 API 契约；不引第三方依赖；不破坏阶段3.5 多目标上下文（kCurrentExamProfileId）。
- schema 保持 v8（不加表不加列），分库 = 每账号独立 .db 文件。
- 现有 79 处 `LocalDb.instance.database` 调用点、`kDemoUserId` getter 全部保持语义不变。
- 测试基座用 `debugFactoryOverride` / `debugPathOverride` / `close()`（不能破坏兼容）。

---

## A. 分库隔离

### LocalDb 改造（lib/local/local_db.dart）
- 新增 `String _activeUserKey = ''`（'' = default 库）、`String _openedKey = ''`。
- `database` getter：若 `_db` 打开且 `_openedKey == _activeUserKey` → 直接返回；否则走 `_reopenForActive()`（close 旧库→按 key 打开新库），用 `_opening` 串行化并发。
- 文件名：`_activeUserKey` 为空 → `kLocalDbFileName`（tillroad_local.db）；否则 `tillroad_local_<key>.db`，key = userId.trim() 前 8 位。
- `debugPathOverride` 优先级最高：设置后固定用该路径、忽略 user key（兼容现有全部测试单库行为）。新增 `static String? debugDirOverride`：设置时 `path = p.join(debugDirOverride, fileName)`，供新分库测试指定临时目录。
- 新增 `Future<void> switchToUser(String userId)`：更新 `_activeUserKey`，若 key 变化则 `await database` 主动重开；key 相同且库已开则 no-op。
- `close()` 保持现有语义（清 _db/_opening），追加 `_openedKey = ''`。
- onConfigure/onCreate/onUpgrade 逻辑原样复用到 `_open()(_key)`。

### 切换钩子（"无缝"= 身份结算后换库，后续读写都落新库；旧库文件保留，切回恢复）
1. `main.dart`：`await initializeApiToken()` 之后、`_initLocalDb()` 之前加 `await LocalDb.instance.switchToUser(kDemoUserId);`（冷启动：已登录→真实库，未登录→default 库）。
2. `lib/widgets/license_gate.dart` `settleIdentityFromProfile`（:67）：`await persistCurrentUserId(id)` 后加 `await LocalDb.instance.switchToUser(id)`。覆盖 verify/静默续验两条门禁路径。
3. `lib/utils/session.dart` `switchApiToken`（:73）：`persistCurrentUserId(newUserId)` 后加 `await LocalDb.instance.switchToUser(newUserId)`（在 clearSessionLocalState 之后，切到新账号库）。
4. `lib/pages/profile_page.dart` `_logout()`（:395）：清 token 后加 `await LocalDb.instance.switchToUser('')`（回 default 库）。`_loadUser()` 兜底 persistCurrentUserId 后同样 switch。
5. `api_token_page.dart` 不改——它只写 token，身份/库切换由门禁 settle 完成。

---

## B. .tillroad 完整迁移通道

### payload schema（version '2.0'，导入兼容 '1.0'）
所有 id 字段用 wire id = `server_id ?? local_id`；外键字段保持原列名、值同样是 wire id。
新增顶层数组（与现有 subjects/knowledge_nodes/questions 并列）：
- `exam_profiles`: {id, exam_type, target_label, target_score, subject_target, exam_date, daily_minutes, source_scope, baseline, status, created_at, updated_at, version}
- `practice_sessions`: {id, subject_id(wire), knowledge_node_id(wire), source, total, correct, wrong, unjudged, accuracy, created_at, updated_at, version}
- `attempts`: {id, question_id(wire), session_id(wire), is_correct, duration_ms, answer_text, mock_exam_id, created_at, updated_at, version}
- `defect_tickets`: {id, exam_profile_id(wire), knowledge_node_id(wire), question_id(wire), question_local_id(wire), stem_snapshot, options_snapshot, answer_snapshot, question_type_snapshot, q_type, error_layer, error_cause, custom_reason, priority, status, verification_round, reopen_count, reopen_reason, closed_at, created_at, updated_at, version}
- `actions`: {id, defect_ticket_local_id(wire), content, done, due, created_at, updated_at, version}
- `verifications`: {id, defect_ticket_local_id(wire), stage, round, verify_type, question_id, result, evidence, verified_at, created_at, version}
- `review_cycles`: {id, cycle_type, period, metrics, completed, created_at, updated_at, version}
- user_id 归属：导出时按导出用户过滤（user_id == userId），导入时统一改写为当前 kDemoUserId（不信任文件的 user 对象）。

### 导出（lib/services/export_service.dart）
- `_buildPayload` 改公开 `Future<Map<String,Object?>> buildPayload(String userId)`（exportQuestions 内部改调用），便于测试。
- 每表用对应 DAO `list(db)`，按 wire id 映射外键，按 user_id 过滤（有 user_id 的表）。
- version 升 '2.0'；保留 subjectIds/nodeIds 映射助手。

### 导入（lib/local/local_import.dart）
- 扩展 `_ParsedFile`：`Map<String, List<Map<String,Object?>>> extraTables`（存 7 张新表原始行）。
- `_parseBytes`：从顶层 pickArray 读取上述 7 个键，原样保留为 wire id 行。
- 新增 `Future<void> restoreTillroadTables(Database db, String userId, _ParsedFile parsed)`，在 `importQuestionsLocally` 的写事务里、题目写完后调用（或在事务后单独事务）。**恢复顺序（父→子）**：exam_profiles → subjects(已有逻辑复用) → knowledge_nodes(已有) → practice_sessions → attempts → defect_tickets → actions + verifications → review_cycles。
- 映射：每表导入时 `wireId → newLocalId()`（或复用本地同 server_id 行），写 `Map<String,String>` 供下游外键翻译；mock_exams/review_cycles 主键 server_id，直接保留 server_id。
- 冲突：按 server_id（有则查 `server_id = ?`）或 questions 的 content_hash 查本地；命中则跳过（保护本地新增），不覆盖。subjects/knowledge_nodes 复用现有名字/路径匹配，不重复建。
- 兼容性：version '1.0' 文件无新数组，restore 直接跳过。

### 测试（新文件 test/phase4_*_test.dart）
- 分库隔离：FFI + debugDirOverride 指向临时目录；switchToUser('userA') 建库写题/练习/缺陷单 → switchToUser('userB') 断言三表空 → 切回 A 断言数据恢复 → 断言磁盘存在两个不同文件。
- 完整迁移：A 库造 7 表数据 → buildPayload('userA') → gzip → switchToUser('userB') 空库 → importQuestionsLocally(bytes) → 断言 7 表行数/字段/外键关联正确、user_id 改写为 userB、重复导入跳过不重复。
- 全量 flutter test 绿 + analyze 0 error/0 warning；build 号 +1（2.1.0+76 → +77）。

### 写入分工（disjoint）
- lead：local_db.dart / main.dart / license_gate.dart / session.dart / profile_page.dart / local_config.dart / pubspec.yaml（A 部分 + 构建号）
- 子代理 export-impl：lib/services/export_service.dart（仅此文件）
- 子代理 import-impl：lib/local/local_import.dart + lib/local/dao/practice_dao.dart（仅此两文件；如需要新 DAO 方法在此文件内加）
- 子代理 test-impl：test/phase4_*_test.dart（新建测试文件，依赖上面完成后再派）
