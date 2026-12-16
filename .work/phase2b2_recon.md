# 阶段2b-2 侦察草稿（进行中）

## 目标
练习交卷/历史/复盘/剩余写路径全部切本地，不改 schema（2a 已建 v8）。

## 已确认基座
- local.dart barrel 已导出：PracticeSessionsDao/AttemptsDao/QuestionDao、kLocalDataRevision、practice_sessions/attempts schema v8。
- practice_dao.dart（阶段2a）：PracticeSessionsDao.listByUser(db,userId,{limit,offset}) 排序 created_at DESC,local_id DESC；AttemptsDao.listBySession(db,sessionId) created_at ASC；listByUser；deleteBySession。公共 CRUD 继承 SyncTableDao（insert/upsert/get/update/delete/list 等）。
- local_schema.dart :452-495：practice_sessions 字段 local_id,server_id,sync_state,user_id,subject_id,knowledge_node_id,source,total,correct,wrong,unjudged,accuracy,created_at,updated_at,version；attempts 字段 local_id,server_id,sync_state,question_id,user_id,session_id,is_correct,duration_ms,answer_text,mock_exam_id,created_at,updated_at,version。questions 表 mastery INTEGER 可空（:324）。
- practice_api.dart 形状：PracticeSubmitResult{sessionId,total,correct,wrong,unjudged,accuracy,createdAt?}；PracticeSessionSummary{id,subjectId?,knowledgeNodeId?,source?,total,correct,wrong,accuracy,createdAt?}；PracticeAnswerRecord{questionId,stem,type,userAnswer?,correctAnswer?,analysis?,isCorrect?,durationMs?,options,isMine}；PracticeSessionDetail{session,answers}；PracticeLocalAnswer{questionId,userAnswer?,correctAnswer?,isCorrect?,hasAnswer}；PracticeAnswerInput{questionId,userAnswer?,isCorrect?,durationMs?}。PracticeApi.submitSession POST /practice-sessions；listSessions GET；getSession GET。
- local_practice.dart :324 submitPracticeLocally 目前纯汇总（不落库），:143 LocalPracticeSubmit.toSubmitResult()，:185 newLocalSessionId() → local-<uuid>。
- practice_answering_page.dart :216 _submit：_canUploadToCloud(整轮都是云端题 localOnlyQuestionIds.isEmpty, :158) → _api.submitSession :270；否则 _submitLocallyOnly :314 → submitPracticeLocally。要改成两条都走本地事务落库。
- kLocalDataRevision 定义在 first_fill.dart 并由 barrel 导出；本地写后 .value++ 触发缓存失效。

## 测试基座
- test/first_fill_question_test.dart :27-55 sqflite ffi + LocalDb.debugPathOverride + kLocalDbReady=true + SharedPreferences mock；MockClient 假 HTTP。

## 待侦察（3 个并行子任务）
- recon-practice：三页面精确调用点 + 转缺陷单入口 + setMastery 签名。
- recon-review：review_page/review_api 字段形状 + 本地聚合数据源。
- recon-writepaths：exam_config 删档案级联 + question_edit 写本地 + kLocalDataRevision++ 全库分布。
