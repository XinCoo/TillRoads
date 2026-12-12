// 本地模考：组卷 / 作答 / 本地判分 / 本地报告（任务 D2/D3）。
//
// ── 为什么不用 `SyncTableDao` ────────────────────────────────────────────────
// `SyncTableDao`（dao/sync_table_dao.dart）是为「云端表的本地投影」写的：它假定
//   · 主键是 `server_id`，或至少有一对 (local_id, server_id) 与 `sync_state`；
//   · 每次写都要维护 `sync_state` / `version` 这套同步元数据；
//   · 行是**扁平**的，一个 Dart 对象 ↔ 一行。
// 本地模考三条都不满足：
//   · `mock_exam_local` 的主键是 `local_id`，`server_id` 只是「将来推送成功后回填」
//     的旁路列（D4 才用），现在恒为 NULL；
//   · 组卷是「1 张卷 + N 行题目快照」的**单事务**写入，且必须先查可用题量、不足
//     就整体回滚 —— 这是业务事务，不是 CRUD；
//   · 交卷是「逐题回填判分结果 + 生成并 upsert 报告」的多表写。
// 硬套 `SyncTableDao` 会得到一堆用不上的同步列赋值，还要在 DAO 外面额外写事务，
// 反而更难读。这里直接写 raw SQL：语句数量有限（每个函数 1–3 条），且都是
// 「这张卷的题」「这张卷的报告」这种一屏能看懂的查询。
//
// ── 判分口径 ────────────────────────────────────────────────────────────────
// 必须与 `server/mock_report.mjs` 的 `normalizeAnswerText` / `gradeAnswer` /
// `isAutoGradable` 以及 `pages/practice_answering_page.dart` 的本地判分三者一致：
//   · 选择题：按**选项集合**比（用户答案 `BD` 与标准答案 `DB` 等价）；
//   · 填空/计算/简答等文本题：NFKC 折半角 → 去空白 → 去中英文标点 → 大写 → 逐字比；
//   · 主观题（`is_subjective` 或 `essay` / `short_answer`）与「题库无标准答案」的题
//     **不判分**（`is_correct = NULL`），不计入正确率分母。
// 中文标点必须归一，且**不能**用 `[^A-Za-z]` 那种写法 —— 那会把汉字全部吃掉
// （`practice_answering_page.dart` 里 m42080 的注释记录了这个真实事故）。
//
// ── 报告形状 ────────────────────────────────────────────────────────────────
// `mock_reports.report` 存的是**服务端报告形状的 JSON**（键名照抄
// `server/mock_report.mjs` 的返回值），因此 `MockReport.fromJson` 不必区分来源，
// `mock_report_page.dart` 一行渲染逻辑都不用改。
//
// ── 降级策略 ────────────────────────────────────────────────────────────────
// 所有公开函数在 `kLocalDbReady == false` 时抛 [LocalDbUnavailableException]，
// **不静默退回云端**：模考是「离线也要能做」的功能，静默走网络会让用户以为
// 成绩存在本地（实际没存），等断网时才发现报告不见了。

import 'dart:convert';
import 'dart:math' as math;

import 'package:sqflite/sqflite.dart';

import '../api/mock_api.dart' as api;
import '../config/local_config.dart';
import 'dao/dao_base.dart';
import 'dao/question_dao.dart' show LocalQuestion, LocalQuestionOption, LocalQuestionSource, QuestionDao;
import 'local_db.dart';
import 'write_queue.dart' show newLocalId;

// ─────────────────────────────────────────────────────────────────────────────
// 常量
// ─────────────────────────────────────────────────────────────────────────────

/// 无法归属到考点的题，在 `module_accuracy` / `avg_duration_ms` 里用这个键兜底。
///
/// 与后端 `server/mock_report.mjs` 的 `UNGROUPED` **逐字一致** —— 报告页与前端
/// 模型 `MockModuleAccuracy.displayTitle` 都按这个字面量判「未归属考点」。
const String kMockUngrouped = '__ungrouped__';

/// 本地卷的状态值（`mock_exam_local.status`）。
abstract final class LocalMockStatus {
  /// 已组卷、未交卷。
  static const String created = 'created';

  /// 已交卷（报告已生成）。
  static const String submitted = 'submitted';
}

// ─────────────────────────────────────────────────────────────────────────────
// 异常
// ─────────────────────────────────────────────────────────────────────────────

/// 本地库不可用（`kLocalDbReady == false`）。
///
/// 页面捕获它后显示「本地数据库不可用」，**不要**回落到云端组卷 ——
/// 见本文件头部「降级策略」。
class LocalDbUnavailableException implements Exception {
  const LocalDbUnavailableException([this.detail]);

  /// `kLocalDbUnavailableReason`（初始化失败的具体原因），便于排查。
  final String? detail;

  @override
  String toString() => detail == null || detail!.isEmpty
      ? '本地数据库不可用'
      : '本地数据库不可用：$detail';
}

/// 可用题不足（题库里抽不到 [requested] 题）。
///
/// 与后端 400 `INSUFFICIENT_QUESTIONS` 的 `{available, requested}` 同语义，
/// 页面据此在「题量」字段下方做内联提示（不弹 alert）。
class InsufficientQuestionsException implements Exception {
  const InsufficientQuestionsException({
    required this.available,
    required this.requested,
  });

  /// 抽题范围内实际可用的题数。
  final int available;

  /// 本次需要的题数。
  final int requested;

  /// 拼成任务书要求的那句话。
  ///
  /// 文案与 `mock_create_page._insufficientMessage` 一致（该函数是 ApiException 版，
  /// 本地版在这里，避免页面为了两种异常各写一套分支）。
  String message({String rangeLabel = '该范围'}) {
    if (available <= 0) {
      return '题库中$rangeLabel还没有题目，请换范围或先导入题目';
    }
    return '题库中$rangeLabel仅剩 $available 题，请减少题量或换范围（本次要 $requested 题）';
  }

  @override
  String toString() => message();
}

/// 本地卷不存在 / 状态不对（例如重复交卷）。
class LocalMockExamException implements Exception {
  const LocalMockExamException(this.message);

  final String message;

  @override
  String toString() => message;
}

// ─────────────────────────────────────────────────────────────────────────────
// 模型
// ─────────────────────────────────────────────────────────────────────────────

/// 一张本地模考卷（`mock_exam_local` 的一行）。
class LocalMockExam {
  const LocalMockExam({
    required this.localId,
    required this.mode,
    required this.status,
    required this.createdAt,
    required this.updatedAt,
    this.serverId,
    this.examProfileId,
    this.subjectId,
    this.knowledgeNodeId,
    this.durationLimitMs,
    this.startedAt,
    this.submittedAt,
    this.version = 1,
  });

  final String localId;

  /// 推送成功后回填（D4）；本地创建时恒为 null。
  final String? serverId;

  final String? examProfileId;

  /// `module`（模块模考）/ `full`（整套限时）。
  final String mode;

  final String? subjectId;
  final String? knowledgeNodeId;
  final int? durationLimitMs;

  /// [LocalMockStatus.created] / [LocalMockStatus.submitted]。
  final String status;

  final String? startedAt;
  final String? submittedAt;
  final String createdAt;
  final String updatedAt;
  final int version;

  bool get isSubmitted => status == LocalMockStatus.submitted;

  /// 与 `MockExam.modeLabel` 同一套文案。
  String get modeLabel => mode == 'full' ? '整套限时' : '模块模考';

  static LocalMockExam fromRow(Map<String, Object?> row) => LocalMockExam(
        localId: row['local_id']! as String,
        serverId: row['server_id'] as String?,
        examProfileId: row['exam_profile_id'] as String?,
        mode: (row['mode'] as String?) ?? 'module',
        subjectId: row['subject_id'] as String?,
        knowledgeNodeId: row['knowledge_node_id'] as String?,
        durationLimitMs: _intOrNull(row['duration_limit_ms']),
        status: (row['status'] as String?) ?? LocalMockStatus.created,
        startedAt: row['started_at'] as String?,
        submittedAt: row['submitted_at'] as String?,
        createdAt: (row['created_at'] as String?) ?? '',
        updatedAt: (row['updated_at'] as String?) ?? '',
        version: _intOrNull(row['version']) ?? 1,
      );

  /// 转成 `MockExam`，供列表页 / 答题页复用既有组件。
  ///
  /// `report` 传的是**已解析的报告 JSON**（未交卷时为 null），这样
  /// `MockExam.isSubmitted` / `_ExamCard` 读正确率的逻辑不用改。
  api.MockExam toMockExam({
    Map<String, Object?>? report,
    List<api.MockExamEntry> entries = const <api.MockExamEntry>[],
  }) {
    return api.MockExam(
      id: localId,
      examProfileId: examProfileId ?? '',
      mode: mode,
      durationLimitMs: durationLimitMs,
      entries: entries,
      report: report,
      createdAt: _parseDate(createdAt) ?? DateTime.now(),
      submittedAt: isSubmitted ? _parseDate(submittedAt ?? updatedAt) : null,
      version: version,
    );
  }
}

/// 卷内一道题的快照（`mock_exam_questions` 的一行）。
///
/// 为什么带 `stem` / `options` / `answer` / `analysis` 的**副本**：
/// 题目在组卷后可能被编辑或软删，而已交卷的报告必须永远复现当时的题面
/// （详见 `local_schema.dart` 的 v4 注释）。
class LocalMockQuestion {
  const LocalMockQuestion({
    required this.localId,
    required this.mockExamLocalId,
    required this.seq,
    required this.stem,
    required this.type,
    this.questionLocalId,
    this.questionServerId,
    this.options = const <LocalQuestionOption>[],
    this.answer,
    this.analysis,
    this.isSubjective = false,
    this.userAnswer,
    this.isCorrect,
    this.durationMs,
    this.selfJudged,
  });

  final String localId;
  final String mockExamLocalId;

  /// 答题顺序（0 开始）。
  final int seq;

  /// 题库里的 `questions.local_id`（题目被删也保留这个引用）。
  final String? questionLocalId;

  /// 云端题的 `server_id`（本地题没有）。D4 推送时用。
  final String? questionServerId;

  final String stem;

  /// `choice` / `multi` / `judge` / `fill` / `calculation` / `short_answer` /
  /// `essay` / `material` / `subjective`。
  final String type;

  final List<LocalQuestionOption> options;
  final String? answer;
  final String? analysis;
  final bool isSubjective;

  /// 用户作答（选择题是选项 key 拼接，如 `BD`；文本题是原文）。
  final String? userAnswer;

  /// 三态：null = 未判分，false = 错，true = 对（与后端 jsonb 同语义）。
  final bool? isCorrect;

  final int? durationMs;

  /// 主观题自评（本轮不写，预留给后续）。
  final bool? selfJudged;

  /// 是否有可自动判分的标准答案。
  bool get hasAnswer => (answer ?? '').trim().isNotEmpty;

  /// 是否用多行输入框作答 —— 与 `MockQuestion.wantsFreeText` **同一条判据**
  /// （`isSubjective || type != 'choice'`），因为答题页按 `MockQuestion` 渲染。
  bool get wantsFreeText => isSubjective || type != 'choice';

  /// 转成页面用的 `MockQuestion`。
  ///
  /// `questionId` 用 `questionLocalId ?? localId`：答题页以 `questionId` 作为
  /// `_answers` 的键，本地唯一、稳定即可；优先用题库 id 是为了「同一道题在
  /// 多张卷里」统计口径一致（虽然本轮报告用不到）。
  api.MockQuestion toMockQuestion() {
    return api.MockQuestion(
      questionId: questionLocalId ?? localId,
      subjectId: '',
      knowledgeNodeId: '',
      type: type,
      stem: stem,
      options: options
          .map((LocalQuestionOption o) => api.MockOption(key: o.key, text: o.text))
          .toList(growable: false),
      difficulty: null,
      isSubjective: isSubjective,
    );
  }

  static LocalMockQuestion fromRow(Map<String, Object?> row) => LocalMockQuestion(
        localId: row['local_id']! as String,
        mockExamLocalId: (row['mock_exam_local_id'] as String?) ?? '',
        seq: _intOrNull(row['seq']) ?? 0,
        questionLocalId: row['question_local_id'] as String?,
        questionServerId: row['question_server_id'] as String?,
        stem: (row['stem'] as String?) ?? '',
        type: (row['type'] as String?) ?? 'choice',
        options: _parseOptions(row['options']),
        answer: row['answer'] as String?,
        analysis: row['analysis'] as String?,
        isSubjective: (_intOrNull(row['is_subjective']) ?? 0) != 0,
        userAnswer: row['user_answer'] as String?,
        isCorrect: _boolOrNull(row['is_correct']),
        durationMs: _intOrNull(row['duration_ms']),
        selfJudged: _boolOrNull(row['self_judged']),
      );

  LocalMockQuestion copyWith({
    String? userAnswer,
    bool? isCorrect,
    int? durationMs,
    bool? selfJudged,
  }) {
    return LocalMockQuestion(
      localId: localId,
      mockExamLocalId: mockExamLocalId,
      seq: seq,
      questionLocalId: questionLocalId,
      questionServerId: questionServerId,
      stem: stem,
      type: type,
      options: options,
      answer: answer,
      analysis: analysis,
      isSubjective: isSubjective,
      userAnswer: userAnswer ?? this.userAnswer,
      isCorrect: isCorrect ?? this.isCorrect,
      durationMs: durationMs ?? this.durationMs,
      selfJudged: selfJudged ?? this.selfJudged,
    );
  }
}

// ─────────────────────────────────────────────────────────────────────────────
// 组卷
// ─────────────────────────────────────────────────────────────────────────────

/// 本地组卷：按范围随机抽 [questionCount] 题，写一张卷 + N 行题目快照。
///
/// 抽题范围与后端 `server/repositories/mock_exams.mjs` 的 `create` 一致：
///   · `mode == 'full'`   → 按 `subjectId` 抽整科
///   · `mode == 'module'` → 按 `knowledgeNodeId` 抽单个考点
/// （`QuestionDao.listForPractice` 里「考点优先于科目」的优先级刚好与之吻合。）
///
/// **单事务**：卷与题目要么全落库、要么全不落 —— 否则会留下「有卷无题」的空卷，
/// 答题页进去就是白屏。题量不足在事务开始**之前**就查出来并抛
/// [InsufficientQuestionsException]，所以正常情况下不会走到回滚；
/// 但写入中途的异常（磁盘满、SQL 写错）仍靠事务兜底。
Future<LocalMockExam> createLocalMockExam({
  required String examProfileId,
  required String mode,
  required int questionCount,
  required String userId,
  String? subjectId,
  String? knowledgeNodeId,
  int? durationLimitMs,
  LocalQuestionSource source = LocalQuestionSource.all,
}) async {
  final Database db = await _dbOrThrow();

  if (mode != 'full' && mode != 'module') {
    throw LocalMockExamException('未知的模考模式：$mode（只支持 full / module）');
  }
  if (mode == 'module' && (knowledgeNodeId == null || knowledgeNodeId.isEmpty)) {
    throw const LocalMockExamException('模块模考需要指定考点');
  }
  if (mode == 'full' && (subjectId == null || subjectId.isEmpty)) {
    throw const LocalMockExamException('整套限时模考需要指定科目');
  }
  if (questionCount <= 0) {
    throw LocalMockExamException('题量必须为正数（收到 $questionCount）');
  }

  const QuestionDao qdao = QuestionDao();

  // 抽题范围只认「与模式对应的那一个」，与后端一致：
  // module 只看考点，full 只看科目（不会退化成「考点为空就按科目抽」）。
  final String? scopeNode = mode == 'module' ? knowledgeNodeId : null;
  final String? scopeSubject = mode == 'full' ? subjectId : null;

  // 1) 先数可用题量 —— 不足时不写任何行（任务书要求「不落半张卷」）。
  final int available = await qdao.countForPractice(
    db,
    userId: userId,
    subjectId: scopeSubject,
    knowledgeNodeId: scopeNode,
    source: source,
  );
  if (available < questionCount) {
    throw InsufficientQuestionsException(
      available: available,
      requested: questionCount,
    );
  }

  // 2) 随机抽题。SQLite 的 ORDER BY RANDOM() 与后端 ORDER BY random() 同语义。
  final List<LocalQuestion> picked = await qdao.listForPractice(
    db,
    userId: userId,
    subjectId: scopeSubject,
    knowledgeNodeId: scopeNode,
    count: questionCount,
    source: source,
  );
  // 防御：两步之间题库可能被并发软删（例如另一路导入的「恢复」逻辑），
  // 此时数量会少于预期 —— 同样按「题目不够」处理，别写残卷。
  if (picked.length < questionCount) {
    throw InsufficientQuestionsException(
      available: picked.length,
      requested: questionCount,
    );
  }

  final String examLocalId = newLocalId();
  final String now = nowIso();

  // 3) 单事务：卷 + N 行快照。
  await db.transaction((Transaction txn) async {
    await txn.insert('mock_exam_local', <String, Object?>{
      'local_id': examLocalId,
      // server_id 恒 NULL：本地卷没有云端身份，等 D4 推送成功再回填。
      'server_id': null,
      'sync_state': SyncState.pendingCreate,
      'exam_profile_id': examProfileId,
      'mode': mode,
      'subject_id': subjectId,
      'knowledge_node_id': knowledgeNodeId,
      'duration_limit_ms': durationLimitMs,
      'status': LocalMockStatus.created,
      'started_at': now,
      'submitted_at': null,
      'created_at': now,
      'updated_at': now,
      'version': 1,
    });

    for (int i = 0; i < picked.length; i++) {
      final LocalQuestion q = picked[i];
      await txn.insert('mock_exam_questions', <String, Object?>{
        'local_id': newLocalId(),
        'mock_exam_local_id': examLocalId,
        'seq': i,
        'question_local_id': q.localId,
        'question_server_id': q.serverId,
        'stem': q.stem,
        'type': q.type,
        // 快照必须序列化好再落库：题目之后被改/删也不影响这张卷。
        'options': q.options.isEmpty
            ? null
            : jsonEncode(
                q.options.map((LocalQuestionOption o) => o.toJson()).toList(growable: false),
              ),
        'answer': q.answer,
        'analysis': q.analysis,
        'is_subjective': q.isSubjective ? 1 : 0,
        'user_answer': null,
        'is_correct': null,
        'duration_ms': null,
        'self_judged': null,
      });
    }
  });

  return LocalMockExam(
    localId: examLocalId,
    examProfileId: examProfileId,
    mode: mode,
    subjectId: subjectId,
    knowledgeNodeId: knowledgeNodeId,
    durationLimitMs: durationLimitMs,
    status: LocalMockStatus.created,
    startedAt: now,
    createdAt: now,
    updatedAt: now,
  );
}

// ─────────────────────────────────────────────────────────────────────────────
// 读卷
// ─────────────────────────────────────────────────────────────────────────────

/// 读一张本地卷的元数据；不存在返回 null。
Future<LocalMockExam?> getLocalMockExam(String localId) async {
  final Database db = await _dbOrThrow();
  final List<Map<String, Object?>> rows = await db.query(
    'mock_exam_local',
    where: 'local_id = ?',
    whereArgs: <Object?>[localId],
    limit: 1,
  );
  return rows.isEmpty ? null : LocalMockExam.fromRow(rows.first);
}

/// 读一张本地卷的题目快照，按 `seq` 升序（= 答题顺序）。
Future<List<LocalMockQuestion>> listLocalMockQuestions(String localId) async {
  final Database db = await _dbOrThrow();
  final List<Map<String, Object?>> rows = await db.query(
    'mock_exam_questions',
    where: 'mock_exam_local_id = ?',
    whereArgs: <Object?>[localId],
    orderBy: 'seq ASC',
  );
  return rows.map(LocalMockQuestion.fromRow).toList(growable: false);
}

/// 列表页用：按考试目标（不传则全部）取本地卷，新的在前。
Future<List<LocalMockExam>> listLocalMockExams({String? examProfileId}) async {
  final Database db = await _dbOrThrow();
  final List<Map<String, Object?>> rows = await db.query(
    'mock_exam_local',
    where: examProfileId == null || examProfileId.isEmpty ? null : 'exam_profile_id = ?',
    whereArgs: examProfileId == null || examProfileId.isEmpty
        ? null
        : <Object?>[examProfileId],
    orderBy: 'created_at DESC, local_id DESC',
  );
  return rows.map(LocalMockExam.fromRow).toList(growable: false);
}

/// 列表页用：把本地卷转成 `MockExam`（含已解析的 report，供卡片直接显示正确率）。
///
/// 为什么不复用 `MockExamApi.fetchMockExamsByProfile`：那个端点拿的是云端卷，
/// 本地卷根本没有 server_id（见 `local_schema.dart` 的 v4 注释）。
Future<List<api.MockExam>> listLocalMockExamsAsApi({String? examProfileId}) async {
  final List<LocalMockExam> exams = await listLocalMockExams(examProfileId: examProfileId);
  final List<api.MockExam> out = <api.MockExam>[];
  for (final LocalMockExam e in exams) {
    final List<LocalMockQuestion> questions =
        await listLocalMockQuestions(e.localId);
    // `entries` 对应 `mock_exams.questions` jsonb：卡片只需要题量（plannedCount）
    // 与判分结果，不需要题干，所以这里从快照派生。
    final List<api.MockExamEntry> entries = questions
        .map((LocalMockQuestion q) => api.MockExamEntry(
              questionId: q.questionLocalId ?? q.localId,
              attemptId: null,
              isCorrect: q.isCorrect,
              durationMs: q.durationMs,
            ))
        .toList(growable: false);
    Map<String, Object?>? report;
    if (e.isSubmitted) {
      report = await _readReportJson(e.localId);
    }
    out.add(e.toMockExam(report: report, entries: entries));
  }
  return out;
}

// ─────────────────────────────────────────────────────────────────────────────
// 作答 + 交卷 + 本地判分
// ─────────────────────────────────────────────────────────────────────────────

/// 暂存一题的作答（不判分）。
///
/// 为什么需要它：答题页在**交卷前**把作答落到本地，这样「交卷请求失败」或
/// 「进程被系统杀掉」时卷子不至于一片空白（与云端流程里 `answers` 只在
/// 提交时才上传不同）。判分结果仍由 [submitLocalMockExam] 统一算 ——
/// 暂存只是数据落盘，不算成绩。
Future<void> saveLocalMockAnswer(
  String localId, {
  required String questionId,
  required String answerText,
  int? durationMs,
}) async {
  final Database db = await _dbOrThrow();
  // questionId 是「题库 id 或快照行 id」（见 `LocalMockQuestion.toMockQuestion`），
  // 两个都试一次，调用方不必关心是哪种。
  final int updated = await db.rawUpdate(
    'UPDATE mock_exam_questions SET user_answer = ?, duration_ms = ? '
    'WHERE mock_exam_local_id = ? AND (question_local_id = ? OR local_id = ?)',
    <Object?>[answerText, durationMs, localId, questionId, questionId],
  );
  if (updated == 0) {
    throw LocalMockExamException('卷 $localId 里没有题目 $questionId');
  }
  await db.update(
    'mock_exam_local',
    <String, Object?>{'updated_at': nowIso()},
    where: 'local_id = ?',
    whereArgs: <Object?>[localId],
  );
}

/// 交卷：逐题本地判分 + 回填 + 生成报告写入 `mock_reports`。
///
/// [answers] 的键是「题目 id」（`LocalMockQuestion.toMockQuestion().questionId`），
/// 值为用户作答原文；[durationsMs] 同键，值为该题停留毫秒。
/// **未出现在 [answers] 里的题**（或空串作答）按「有标准答案但没作答 = 错」处理
/// （与后端 `gradeAnswer` 的 `actual === '' → false` 一致）。
///
/// 重复交卷抛 [LocalMockExamException]（对应云端 409 `already_submitted`）。
Future<LocalMockExam> submitLocalMockExam(
  String localId, {
  required Map<String, String> answers,
  required Map<String, int> durationsMs,
}) async {
  final Database db = await _dbOrThrow();

  final LocalMockExam? exam = await getLocalMockExam(localId);
  if (exam == null) {
    throw LocalMockExamException('本地模考卷不存在：$localId');
  }
  if (exam.isSubmitted) {
    throw const LocalMockExamException('该卷已交卷');
  }

  final List<LocalMockQuestion> questions = await listLocalMockQuestions(localId);
  if (questions.isEmpty) {
    throw LocalMockExamException('本地模考卷 $localId 没有题目，无法交卷');
  }

  final String now = nowIso();

  // 判分在内存里算完再一次性落库：事务里只做纯 INSERT/UPDATE，
  // 避免把「按集合比答案」这类逻辑夹在事务里（写起来慢、错起来难查）。
  final List<LocalMockQuestion> graded = <LocalMockQuestion>[];
  for (final LocalMockQuestion q in questions) {
    final String qid = q.questionLocalId ?? q.localId;
    final String raw = (answers[qid] ?? answers[q.localId] ?? '').trim();
    // `optionCount` 必须传：选择题要按「选项集合」比（`AB` ≡ `BA`、`A,B` ≡ `AB`），
    // 漏了它就会退化成文本逐字比较，把顺序不同的正确作答判成错。
    final bool? isCorrect = gradeMockAnswer(
      type: q.type,
      isSubjective: q.isSubjective,
      standardAnswer: q.answer,
      userAnswer: raw,
      optionCount: q.options.length,
    );
    graded.add(q.copyWith(
      userAnswer: raw.isEmpty ? null : raw,
      isCorrect: isCorrect,
      durationMs: durationsMs[qid] ?? durationsMs[q.localId] ?? 0,
    ));
  }

  await db.transaction((Transaction txn) async {
    for (final LocalMockQuestion g in graded) {
      await txn.update(
        'mock_exam_questions',
        <String, Object?>{
          'user_answer': g.userAnswer,
          // 三态落库：null 保持 null（SQLite 里 is_correct 可空）。
          'is_correct': g.isCorrect == null ? null : (g.isCorrect! ? 1 : 0),
          'duration_ms': g.durationMs,
        },
        where: 'local_id = ? AND mock_exam_local_id = ?',
        whereArgs: <Object?>[g.localId, localId],
      );
    }

    await txn.update(
      'mock_exam_local',
      <String, Object?>{
        'status': LocalMockStatus.submitted,
        'submitted_at': now,
        'updated_at': now,
        'version': exam.version + 1,
      },
      where: 'local_id = ?',
      whereArgs: <Object?>[localId],
    );

    // 报告：先算 JSON 再 upsert —— `mock_exam_local_id` 是主键，用
    // INSERT OR REPLACE 保证「同一张卷重复生成报告」不会留下两行。
    final Map<String, Object?> reportJson =
        await _buildReportJson(exam, graded, txn: txn);
    await txn.insert(
      'mock_reports',
      <String, Object?>{
        'mock_exam_local_id': localId,
        'report': jsonEncode(reportJson),
        'created_at': now,
        'updated_at': now,
      },
      conflictAlgorithm: ConflictAlgorithm.replace,
    );
  });

  return LocalMockExam(
    localId: exam.localId,
    serverId: exam.serverId,
    examProfileId: exam.examProfileId,
    mode: exam.mode,
    subjectId: exam.subjectId,
    knowledgeNodeId: exam.knowledgeNodeId,
    durationLimitMs: exam.durationLimitMs,
    status: LocalMockStatus.submitted,
    startedAt: exam.startedAt,
    submittedAt: now,
    createdAt: exam.createdAt,
    updatedAt: now,
    version: exam.version + 1,
  );
}

// ─────────────────────────────────────────────────────────────────────────────
// 判分（与 server/mock_report.mjs 同口径）
// ─────────────────────────────────────────────────────────────────────────────

/// 判分时忽略的字符：空白（含全角空格）与常见全半角标点。
///
/// 与 `server/mock_report.mjs` 的 `IGNORED_IN_ANSWER_RE` **逐字对应**：
/// ```js
/// const IGNORED_IN_ANSWER_RE = /[\s\u3000，。！？；：（）【】《》、,.!?;:()[\]<>"'`]/g;
/// ```
/// ★ 刻意列白名单而**不用** `[^\p{L}\p{N}]` 或 `[^A-Za-z]`：
///   前者在 Dart 的 RegExp 里拿不到 Unicode 属性（要 `unicode: true` + 复杂类），
///   后者会把汉字全部吃掉（m42080 的真实事故，见 practice_answering_page.dart）。
final RegExp _ignoredInAnswer = RegExp(
  r'''[\s\u3000，。！？；：（）【】《》、,.!?;:\(\)\[\]<>"'`]''',
);

/// 全角 ASCII（U+FF01–U+FF5E）→ 半角。
///
/// 对应 JS 的 `String.prototype.normalize('NFKC')`。Dart 没有内置 NFKC，
/// 但判分场景只需要「全角字母/数字/标点折半角」，这一段映射就够；
/// 全角空格（U+3000）单独在 [_ignoredInAnswer] 里当空白忽略。
final RegExp _fullwidthAscii = RegExp(r'[\uFF01-\uFF5E]');

/// 答案归一：折半角 → 去空白 → 去中英文标点 → 大写。
///
/// 与 `server/mock_report.mjs` 的 `normalizeAnswerText` 以及
/// `pages/practice_answering_page.dart` 的 `_normalizeFreeText` 三者一致。
/// 不做同义词 / 数学等价 / 单位换算 —— 那是「智能判分」，不在 MVP 范围。
String normalizeMockAnswerText(Object? value) {
  if (value == null) return '';
  final String folded = value.toString().replaceAllMapped(
        _fullwidthAscii,
        (Match m) => String.fromCharCode(m.group(0)!.codeUnitAt(0) - 0xFEE0),
      );
  return folded.replaceAll(_ignoredInAnswer, '').toUpperCase();
}

/// 该题能否自动判分 —— 与后端 `isAutoGradable` 同口径。
///
/// 主观题（`isSubjective`）与 `essay` / `short_answer` 没有唯一答案，
/// 自动判分必然错，故返回 false，其作答记为 `isCorrect = null`（不进分母）。
bool isMockAutoGradable({required String type, required bool isSubjective}) {
  if (isSubjective) return false;
  if (type == 'essay' || type == 'short_answer') return false;
  return true;
}

/// 判一道题。
///
/// - 返回 `null`：无法判分（主观题 / 题库无标准答案）→ 不计入正确率分母；
/// - 返回 `false`：有标准答案但没作答，或答错；
/// - 返回 `true`：答对。
///
/// 选择题按**选项集合**比（`BD` == `DB`），文本题按归一后逐字比。
/// 判据是「这道题有没有选项」而不是车型 —— 与 `practice_answering_page`
/// 的 `question.wantsFreeText` 一致：**没有选项的题只能文本比**。
bool? gradeMockAnswer({
  required String type,
  required bool isSubjective,
  String? standardAnswer,
  String? userAnswer,
  int optionCount = 0,
}) {
  if (!isMockAutoGradable(type: type, isSubjective: isSubjective)) return null;

  final String expected = _normalizeAnswerValue(standardAnswer, optionCount: optionCount);
  // 题库里没有标准答案（answer 为 null/空）时不能判错 —— 那是数据缺失，不是用户答错。
  if (expected.isEmpty) return null;

  final String actual = _normalizeAnswerValue(userAnswer, optionCount: optionCount);
  if (actual.isEmpty) return false; // 有标准答案但没作答 = 错
  return actual == expected;
}

/// 答案归一：选择题走「选项集合」，其余走「文本归一」。
///
/// 为什么用 [optionCount] 而不是 `type == 'choice'` 判别：题库里出现过
/// `type=choice` 但选项字段为空的脏数据（答题页遇到它会退回自由输入框），
/// 那种情况下用户给的是文本，按集合比会把正确答案判错。给一个退路：
/// 没有选项就当文本比，与答题页的渲染分支对齐。
String _normalizeAnswerValue(Object? raw, {required int optionCount}) {
  if (raw == null) return '';
  final String s = raw.toString();
  if (optionCount > 0) return _normalizeChoiceAnswer(s);
  return normalizeMockAnswerText(s);
}

/// 选择题答案归一：抽出所有字母 → 排序 → 拼接（`BD` 与 `DB` 都变 `BD`）。
///
/// 与 `practice_answering_page` 的 `_normalizeAnswer`（`selected.join('')` 后
/// 按字母排序）同思路，但**不能用** `split(RegExp(r'[^A-Za-z]'))` 去「切」：
/// 这里只处理选择题答案，答案里出现汉字本身就是脏数据，直接按字母提取更稳。
String _normalizeChoiceAnswer(String raw) {
  final Iterable<String> keys = RegExp(r'[A-Za-z]')
      .allMatches(raw.toUpperCase())
      .map((RegExpMatch m) => m.group(0)!);
  final List<String> parts = keys.toList(growable: false)..sort();
  return parts.join();
}

// ─────────────────────────────────────────────────────────────────────────────
// 报告
// ─────────────────────────────────────────────────────────────────────────────

/// 读本地报告（未生成/不存在时抛 [LocalMockExamException]）。
///
/// 返回的 `MockReport` 是**服务端同形状**的，因此 `mock_report_page.dart`
/// 的渲染逻辑一行都不用改。
Future<api.MockReport> loadLocalMockReport(String localId) async {
  _assertDbReady();
  final Map<String, Object?>? json = await _readReportJson(localId);
  if (json == null) {
    throw LocalMockExamException('本地模考卷 $localId 还没有报告（未交卷？）');
  }
  return api.MockReport.fromJson(json);
}

/// 读本地报告的**原始 JSON**（`Map`），未交卷返回 null。
///
/// 报告页在「本地优先，拿不到再回落云端」的改造里需要区分
/// 「本地没有报告」与「本地有报告」，所以单独暴露一个不抛异常的读法。
Future<Map<String, Object?>?> readLocalMockReportJson(String localId) async {
  if (!kLocalDbReady) return null;
  return _readReportJson(localId);
}

/// 重新生成报告（题目/作答被手工修正后修复数据用；正常流程由交卷触发）。
Future<api.MockReport> buildLocalMockReport(String localId) async {
  final Database db = await _dbOrThrow();
  final LocalMockExam? exam = await getLocalMockExam(localId);
  if (exam == null) {
    throw LocalMockExamException('本地模考卷不存在：$localId');
  }
  final List<LocalMockQuestion> questions = await listLocalMockQuestions(localId);
  if (questions.isEmpty) {
    throw LocalMockExamException('本地模考卷 $localId 没有题目，无法生成报告');
  }

  final Map<String, Object?> reportJson = await _buildReportJson(exam, questions);
  final String now = nowIso();
  await db.insert(
    'mock_reports',
    <String, Object?>{
      'mock_exam_local_id': localId,
      'report': jsonEncode(reportJson),
      'created_at': now,
      'updated_at': now,
    },
    conflictAlgorithm: ConflictAlgorithm.replace,
  );
  return api.MockReport.fromJson(reportJson);
}

/// 组装报告 JSON —— 键名与 `server/mock_report.mjs` 的 `reportGenerator` 返回值
/// **逐字一致**（`module_accuracy` / `avg_duration_ms` / `stability` /
/// `defect_repeat_rate` / `strategy_execution` / `v3_candidates` / `overall` /
/// `ungraded_count`），这样 `MockReport.fromJson` 不必区分来源。
///
/// [txn] 非空时在事务里读历史（交卷路径），否则用主连接（修复路径）。
Future<Map<String, Object?>> _buildReportJson(
  LocalMockExam exam,
  List<LocalMockQuestion> questions, {
  DatabaseExecutor? txn,
}) async {
  final DatabaseExecutor exec = txn ?? await _dbOrThrow();

  // ── 逐题聚合（分组键 = 考点）────────────────────────────────────────────
  // ★ 注意：这里用 `knowledge_node_id` 分组的**语义替代物**是「题目快照里的
  //   考点」。但快照表本轮没有存 knowledge_node_id 列（任务书列定义里没有），
  //   于是本地分组退化为按**题型**分组 —— 见下面的说明。
  //
  // 为什么退化为题型：本地模考卷的快照列由任务书钉死（stem/type/options/answer/
  // analysis 等），没有 knowledge_node_id。要么在快照里加列（超出本轮 schema 授权），
  // 要么回查题库（题目可能已被删，且违背「快照可复现」的初衷）。按题型分组是
  // 「不引入假数据」的最小选择，且对用户仍有信息量（选择题 vs 填空题正确率）。
  // 考点维度留给 D4：那时卷子推上云，云端报告有 knowledge_node_id 可分组。
  final Map<String, _ModuleAcc> modules = <String, _ModuleAcc>{};
  final Map<String, _DurationAcc> durations = <String, _DurationAcc>{};

  int correct = 0;
  int wrong = 0;
  int ungraded = 0;
  int gradedTotal = 0;
  int durSum = 0;
  int durCount = 0;

  for (final LocalMockQuestion q in questions) {
    final String key = _groupKeyOf(q);
    final String? title = _groupTitleOf(q);
    final _ModuleAcc acc = modules.putIfAbsent(key, () => _ModuleAcc(title));
    final _DurationAcc dur = durations.putIfAbsent(key, () => _DurationAcc(title));
    if (acc.title == null && title != null) acc.title = title;
    if (dur.title == null && title != null) dur.title = title;

    if (q.isCorrect == true) {
      correct += 1;
      gradedTotal += 1;
      acc.correct += 1;
      acc.total += 1;
    } else if (q.isCorrect == false) {
      wrong += 1;
      gradedTotal += 1;
      acc.total += 1;
    } else {
      ungraded += 1;
      acc.ungraded += 1;
    }

    final int? ms = q.durationMs;
    if (ms != null) {
      dur.count += 1;
      dur.totalMs += ms;
      durSum += ms;
      durCount += 1;
    }
  }

  final Map<String, Object?> moduleAccuracy = <String, Object?>{};
  modules.forEach((String key, _ModuleAcc v) {
    moduleAccuracy[key] = <String, Object?>{
      'title': v.title,
      'correct': v.correct,
      'total': v.total,
      'accuracy': v.total > 0 ? _round6(v.correct / v.total) : null,
      'ungraded': v.ungraded,
    };
  });

  final Map<String, Object?> byNode = <String, Object?>{};
  durations.forEach((String key, _DurationAcc v) {
    byNode[key] = <String, Object?>{
      'title': v.title,
      'count': v.count,
      'avg_duration_ms': v.count > 0 ? (v.totalMs / v.count).round() : null,
    };
  });

  // ── stability：本次 + 历史（最多共 3 次）的变异系数 ──────────────────────
  // 与后端 `reportGenerator` 同算法：把本次与「同 mode + 同 exam_profile 的历史
  // 已提交卷」的正确率放在一起，取前 3 个算总体变异系数（除以 n，不是 n-1）。
  // 样本 < 2 → null（单点无「波动」可言），前端据此显示「首次模考」。
  final List<double> accuracies = <double>[];
  final double? currentAccuracy = gradedTotal > 0 ? correct / gradedTotal : null;
  if (currentAccuracy != null) accuracies.add(_round6(currentAccuracy));

  final List<Map<String, Object?>> history = await exec.rawQuery(
    'SELECT r.report AS report FROM mock_exam_local m '
    'JOIN mock_reports r ON r.mock_exam_local_id = m.local_id '
    'WHERE m.local_id <> ? AND m.status = ? AND m.mode = ? '
    "AND IFNULL(m.exam_profile_id, '') = IFNULL(?, '') "
    'ORDER BY m.submitted_at DESC, m.local_id DESC LIMIT 3',
    <Object?>[
      exam.localId,
      LocalMockStatus.submitted,
      exam.mode,
      exam.examProfileId,
    ],
  );
  for (final Map<String, Object?> row in history) {
    final double? a = _accuracyOfReport(row['report']);
    if (a != null) accuracies.add(_round6(a));
    if (accuracies.length >= 3) break;
  }
  final List<double> window3 =
      accuracies.length > 3 ? accuracies.sublist(0, 3) : accuracies;
  final double? stability =
      window3.length < 2 ? null : _coefficientOfVariation(window3);

  // ── defect_repeat_rate + v3_candidates ──────────────────────────────────
  // 本地没有「模考错题 → 缺陷单」的关联（缺陷单的 question_id 指向云端题，
  // 本地卷的题目快照没有云端 id 的稳定映射：本地题的 server_id 为空）。
  // 因此两项按「口径上正确、数据上为空」返回，而不是伪造：
  //   · repeat_count = 0（无法判定「以前错过并已关闭」）
  //   · v3_candidates = []（无法匹配「已处于 V3 的缺陷单考点」）
  // 这两个指标的本地化是 D4 的范围（本地卷推上云后由云端报告提供）。
  final Map<String, Object?> defectRepeatRate = <String, Object?>{
    'repeat_count': 0,
    'total_wrong': wrong,
    'rate': 0,
  };

  final Map<String, Object?> overall = <String, Object?>{
    'correct': correct,
    // ★ 分母只计**已判分**的题（与后端 `gradedTotal` 同口径）：
    //   主观题与无标准答案的题记在 `ungraded` 里，不进分母。
    'total': gradedTotal,
    'accuracy': gradedTotal > 0 ? _round6(correct / gradedTotal) : null,
    'ungraded': ungraded,
  };

  return <String, Object?>{
    'module_accuracy': moduleAccuracy,
    'avg_duration_ms': <String, Object?>{
      'overall': durCount > 0 ? (durSum / durCount).round() : null,
      'by_knowledge_node': byNode,
    },
    'stability': stability,
    'defect_repeat_rate': defectRepeatRate,
    // 与后端一致：该项刻意不实现，恒 null（前端据此不渲染该卡片）。
    'strategy_execution': null,
    'v3_candidates': const <Object?>[],
    'overall': overall,
    'ungraded_count': ungraded,
  };
}

/// 分组键：本地退化为题型（见 [_buildReportJson] 的说明）。
String _groupKeyOf(LocalMockQuestion q) {
  final String type = q.type.trim();
  return type.isEmpty ? kMockUngrouped : type;
}

/// 分组标题：题型的中文名（`module_accuracy[*].title` 非 null，报告页就不会
/// 退化成显示「考点 xxxxxxxx」）。
String? _groupTitleOf(LocalMockQuestion q) => mockTypeLabel(q.type);

/// 题型标签（与 `question_api.dart` 的 `questionTypeLabel` 同一套文案，
/// 但本地不依赖 api 层，避免 `local` → `api` 的反向耦合）。
String? mockTypeLabel(String type) {
  switch (type) {
    case 'choice':
      return '单选题';
    case 'multi':
      return '多选题';
    case 'judge':
      return '判断题';
    case 'fill':
      return '填空题';
    case 'calculation':
      return '计算题';
    case 'short_answer':
      return '简答题';
    case 'essay':
      return '论述题';
    case 'material':
      return '材料题';
    case 'subjective':
      return '主观题';
    default:
      return type.isEmpty ? null : type;
  }
}

// ─────────────────────────────────────────────────────────────────────────────
// 内部工具
// ─────────────────────────────────────────────────────────────────────────────

/// 断言本地库可用；不可用时抛 [LocalDbUnavailableException]（不静默回落云端）。
void _assertDbReady() {
  if (!kLocalDbReady) {
    throw LocalDbUnavailableException(kLocalDbUnavailableReason);
  }
}

/// 拿连接（先断言可用）。
Future<Database> _dbOrThrow() async {
  _assertDbReady();
  return LocalDb.instance.database;
}

/// 读报告 JSON（不抛异常；未交卷/无行 → null）。
Future<Map<String, Object?>?> _readReportJson(String localId) async {
  final Database db = await _dbOrThrow();
  final List<Map<String, Object?>> rows = await db.query(
    'mock_reports',
    columns: <String>['report'],
    where: 'mock_exam_local_id = ?',
    whereArgs: <Object?>[localId],
    limit: 1,
  );
  if (rows.isEmpty) return null;
  final Object? raw = rows.first['report'];
  if (raw is! String || raw.isEmpty) return null;
  try {
    final Object? decoded = jsonDecode(raw);
    return decoded is Map ? decoded.cast<String, Object?>() : null;
  } catch (_) {
    // 脏数据不该让报告页整页崩（与 `LocalQuestion.fromRow` 的降级同风格）：
    // 返回 null，调用方按「本地没有报告」处理（可回落云端或提示）。
    return null;
  }
}

/// 从历史报告的 JSON 文本里读 `overall.accuracy`（stability 用）。
double? _accuracyOfReport(Object? rawReport) {
  if (rawReport is! String || rawReport.isEmpty) return null;
  try {
    final Object? decoded = jsonDecode(rawReport);
    if (decoded is! Map) return null;
    final Object? overall = decoded['overall'];
    if (overall is! Map) return null;
    final Object? acc = overall['accuracy'];
    if (acc is num) return acc.toDouble();
    if (acc is String) return double.tryParse(acc);
    return null;
  } catch (_) {
    return null;
  }
}

/// 保留 6 位小数 —— 与后端 `round6` 一致（避免 0.6666666666666666 这种浮点尾巴
/// 在「本地报告」与「云端报告」之间产生 1e-17 级的差异）。
double _round6(double x) => (x * 1000000).roundToDouble() / 1000000;

/// 总体变异系数 cv = 标准差 / 均值（除以 n，与后端 `coefficientOfVariation` 一致）。
///
/// 均值 == 0 时 cv 无定义（分母为 0）→ null，避免 Infinity/NaN 流进 JSON。
double? _coefficientOfVariation(List<double> values) {
  final List<double> nums =
      values.where((double v) => v.isFinite).toList(growable: false);
  if (nums.isEmpty) return null;
  final double mean =
      nums.reduce((double a, double b) => a + b) / nums.length;
  if (mean == 0) return null;
  double variance = 0;
  for (final double v in nums) {
    variance += math.pow(v - mean, 2).toDouble();
  }
  variance /= nums.length;
  return _round6(math.sqrt(variance) / mean);
}

List<LocalQuestionOption> _parseOptions(Object? raw) {
  if (raw == null) return const <LocalQuestionOption>[];
  try {
    final Object? decoded = raw is String ? jsonDecode(raw) : raw;
    if (decoded is! List) return const <LocalQuestionOption>[];
    return decoded
        .map(LocalQuestionOption.fromJson)
        .whereType<LocalQuestionOption>()
        .toList(growable: false);
  } catch (_) {
    return const <LocalQuestionOption>[];
  }
}

int? _intOrNull(Object? v) {
  if (v is int) return v;
  if (v is num) return v.toInt();
  if (v is String) return int.tryParse(v);
  return null;
}

/// SQLite 用 INTEGER 0/1 存三态布尔：null 保持 null。
bool? _boolOrNull(Object? v) {
  if (v == null) return null;
  if (v is bool) return v;
  if (v is num) return v != 0;
  if (v is String) {
    final String s = v.toLowerCase();
    if (s == 'true' || s == '1') return true;
    if (s == 'false' || s == '0') return false;
  }
  return null;
}

DateTime? _parseDate(String? raw) =>
    raw == null || raw.isEmpty ? null : DateTime.tryParse(raw)?.toLocal();

/// `module_accuracy` 的累加器（内部用）。
class _ModuleAcc {
  _ModuleAcc(this.title);

  String? title;
  int correct = 0;
  int total = 0;
  int ungraded = 0;
}

/// `avg_duration_ms.by_knowledge_node` 的累加器（内部用）。
class _DurationAcc {
  _DurationAcc(this.title);

  String? title;
  int count = 0;
  int totalMs = 0;
}
