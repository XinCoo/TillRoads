// 练习的本地抽题 + 本地汇总（任务 D1：本地优先第一轮）。
//
// 为什么单独一层，而不让页面直接用 DAO：
//   · `practice_config_page` / `practice_answering_page` 本来只知道
//     `PracticeApi` 的模型（`PracticeQuestion` / `PracticeSubmitResult`）；
//     抽题改成读本地后，页面不该同时 import `dao/question_dao.dart` 与
//     SQLite 类型 —— 那样两个页面的 import 会同时跨到「展示层 + 存储层」，
//     以后同步逻辑（R3 要改 DAO）就会顺着这个口子改到页面。
//   · 这一层只做两件事：把 `LocalQuestion` 映射成 `PracticeQuestion`
//     （+ 保留云端身份），以及在「不上传云端」时把作答汇总成
//     `PracticeSubmitResult` 的形状。
//
// ── 一道题的 id 到底放什么（本文件的核心决定）──────────────────────────────
// 选定方案：`PracticeQuestion.id = serverId ?? localId`，同时用
// [LocalPracticeQuestion] 把 `serverId` / `localId` 单独留一份。
//
// 为什么不直接用 `localId` 当 id（任务书里给的另一种写法）：
//   作答页提交云端会话时 `practice_answers.question_id` 是**外键**指向
//   `questions(id)`（云端 uuid），必须发 uuid。若 `PracticeQuestion.id` 里放的是
//   local_id，提交时就得再反查一次映射表 —— 多一张表、多一次可能对不上的查找。
//
// 为什么不只放 `serverId`：
//   本地导入的私有题云端还没有（`server_id` 为 null），那时 id 会变成空串，
//   结果页的 `_questionOf(questionId)` 按 id 匹配就会全部落空、每道题都显示
//   「（空题面）」。用 `serverId ?? localId` 保证 id 永远非空且在同一轮里唯一。
//
// 所以结论是「id 取云端身份优先、本地身份兜底」，而 `serverId` 单独留着，
// 是因为「这道题能不能上传」这个判定不能靠 id 的字符串去猜 —— 见
// [LocalPracticeQuestion.serverId] 的注释。
import 'dart:convert' show jsonDecode, jsonEncode;
import 'dart:math';

import 'package:sqflite/sqflite.dart';

import '../api/practice_api.dart';
import 'dao/dao_base.dart';
import 'dao/question_dao.dart';
import 'local_db.dart';
import 'dao/practice_dao.dart' show AttemptsDao, PracticeSessionsDao;
import 'first_fill.dart' show kLocalDataRevision;
import 'write_queue.dart' show newLocalId;

import '../logging/app_logger.dart';
/// 本轮练习里的一道题：本地题 + 它在云端的身份（若有）。
///
/// [question] 是页面直接渲染用的模型，`question.id` 已经按
/// 「`serverId ?? localId`」定好（见文件头注释）。
class LocalPracticeQuestion {
  const LocalPracticeQuestion({
    required this.question,
    required this.localId,
    this.serverId,
  });

  /// 展示 / 判分用的题（含 `answer`，所以本地能直接判）。
  final PracticeQuestion question;

  /// 本地库主键（`questions.local_id`）。
  final String localId;

  /// 云端 uuid（`questions.server_id`）。
  ///
  /// 为什么单独留而不是从 id 反推：这是「能不能上传云端会话」的**唯一判据**。
  /// 本地导入的题云端根本没有这一行，拿它的 local_id 去 POST 会被
  /// `practice_answers.question_id` 的外键挡掉（或落成一条挂空的作答记录）。
  /// 存在 null 就说明本轮不能整体上传 —— 见 [LocalPracticePick.hasLocalOnlyQuestions]。
  final String? serverId;

  /// 这道题云端有没有（false = 只存在于本机）。
  bool get isLocalOnly => serverId == null;

  /// 把本地题映射成页面模型。
  ///
  /// `isMine` 取「不是官方题」：本地库里 `is_official = 0` 的行就是当前用户
  /// 自己导入的题（官方题是云端下发、只读）。`hasAnswer` 直接用
  /// [LocalQuestion.hasAnswer]，保证作答页的「自评」分支与本地判分同一口径。
  factory LocalPracticeQuestion.fromLocal(LocalQuestion q) {
    return LocalPracticeQuestion(
      localId: q.localId,
      serverId: q.serverId,
      question: PracticeQuestion(
        id: q.serverId ?? q.localId,
        stem: q.stem,
        type: q.type,
        subjectId: q.subjectId,
        knowledgeNodeId: q.knowledgeNodeId,
        options: q.options
            .map((LocalQuestionOption o) => PracticeOption(key: o.key, text: o.text))
            .toList(growable: false),
        answer: q.answer,
        analysis: q.analysis,
        difficulty: q.difficulty,
        isSubjective: q.isSubjective,
        isMine: !q.isOfficial,
        hasAnswer: q.hasAnswer,
        answerSpec: q.answerSpec.isEmpty ? null : q.answerSpec,
      ),
    );
  }
}

/// 一次本地抽题的结果。
///
/// 形状对齐 `PracticePick`（items / requested / available / insufficient），
/// 但 items 是 [LocalPracticeQuestion] —— 页面靠它拿 `serverId`。
class LocalPracticePick {
  const LocalPracticePick({
    required this.items,
    required this.requested,
    required this.available,
  });

  final List<LocalPracticeQuestion> items;

  /// 用户要的题量。
  final int requested;

  /// 该范围本地实际有多少题（可能 < requested）。
  final int available;

  bool get isEmpty => items.isEmpty;

  /// 题量不够（要的比有的多）—— 配置页据此弹「只有 N 道，是否按 N 道开始？」。
  bool get insufficient => items.length < requested;

  /// 本轮是否含「云端没有」的题。
  ///
  /// 有的话整轮**跳过上传**：云端 `practice_answers.question_id` 有外键，
  /// 缺一道就整次会话都提交不了；部分上传会得到一条「题数对不上」的半截记录，
  /// 比不上传更糟。所以这里是「有一道本地题 → 整轮走本地」。
  bool get hasLocalOnlyQuestions => items.any((LocalPracticeQuestion q) => q.isLocalOnly);

  /// 页面渲染用的纯题列表（结果页、答题页都不用关心 serverId 时取这个）。
  List<PracticeQuestion> get questions =>
      items.map((LocalPracticeQuestion q) => q.question).toList(growable: false);
}

/// 一次练习的本地汇总。
///
/// 口径与后端 `server/repositories/practice_sessions.mjs` 一致：
///   · `total` 是作答条数（含未判定）；
///   · `correct` / `wrong` 只数 true / false；
///   · `unjudged` 是 `isCorrect == null`（跳过、或公共题没自评）；
///   · `accuracy` 是**百分比**且保留一位小数，分母是 `total`
///     （后端：`Math.round(correct / total * 1000) / 10`）。
/// 之所以严格对齐：不上传时用户看到的是这里的值，上传时看到的是后端的值，
/// 两个口径不一致会让「同样的作答算出不同正确率」。
class LocalPracticeSubmit {
  const LocalPracticeSubmit({
    required this.total,
    required this.correct,
    required this.wrong,
    required this.unjudged,
    required this.accuracy,
    required this.createdAt,
  });

  final int total;
  final int correct;
  final int wrong;
  final int unjudged;

  /// 正确率百分比（0–100，一位小数）。
  final double accuracy;
  final DateTime createdAt;

  /// 转成结果页要的 `PracticeSubmitResult`。
  ///
  /// [sessionId] 允许为空串：本地模式没有云端会话 id，结果页的
  /// 「查看历史详情」入口据此隐藏（页面不得因空串崩）。默认给
  /// [newLocalSessionId] 的 `local-<uuid>` 形状，方便日志里区分本地轮次。
  PracticeSubmitResult toSubmitResult({String? sessionId}) {
    return PracticeSubmitResult(
      sessionId: sessionId ?? newLocalSessionId(),
      total: total,
      correct: correct,
      wrong: wrong,
      unjudged: unjudged,
      accuracy: accuracy,
      createdAt: createdAt,
    );
  }
}

/// 本地一次练习的会话 id（本地模式用，不是云端 uuid）。
///
/// 形状 `local-<uuid v4>`：调试时一眼能看出「这条没有云端记录」。
/// 不用 `write_queue.dart` 的 `newLocalId()` 是为了不让本地练习这一层
/// 依赖写队列（它们在 R4 之后会各自演进）。
String newLocalSessionId() {
  final Random rng = Random.secure();
  final List<int> bytes = List<int>.generate(16, (_) => rng.nextInt(256));
  bytes[6] = (bytes[6] & 0x0f) | 0x40;
  bytes[8] = (bytes[8] & 0x3f) | 0x80;
  String hex(int b) => b.toRadixString(16).padLeft(2, '0');
  final String s = bytes.map(hex).join();
  return 'local-${s.substring(0, 8)}-${s.substring(8, 12)}-'
      '${s.substring(12, 16)}-${s.substring(16, 20)}-${s.substring(20)}';
}

/// 本地抽题（练习用）。
///
/// 与云端 `GET /questions/practice` 的语义对齐：
///   · 范围：`knowledgeNodeId` 优先于 `subjectId`，都不给则全库；
///   · 来源：`mine` = 我导入的（`is_official = 0`）/ `public` = 官方题 /
///     `all` = 并集 —— 判定在 [QuestionDao.listForPractice] 里；
///   · 随机：`ORDER BY RANDOM()`，与后端 `mock_exams.create` 同语义；
///   · 题量不足**不是错误**：先查 `available`，够就按 `count` 抽、
///     不够就按 `available` 抽并把 `insufficient` 置 true，让页面去问用户。
///
/// `available == 0` 时返回空 items（`requested` 仍为用户要的数量），
/// 页面据此显示「这个范围里还没有题目」。
Future<LocalPracticePick> pickPracticeQuestions({
  required String userId,
  String? subjectId,
  String? knowledgeNodeId,
  required int count,
  required LocalQuestionSource source,
  // 默认 true：按「答案待补」语义，空/纯空白答案的题不参与抽取（作答页不传此参）。
  // 仅需验证导入/字段映射等链路、不关心答案过滤的测试可显式传 false。
  bool requireAnswer = true,
}) async {
  final Database db = await LocalDb.instance.database;
  const QuestionDao dao = QuestionDao();

  // ★ id 空间对齐：配置页的下拉 id 是 `server_id ?? local_id`（见
  // loadPracticeSubjects / loadKnowledgeNodes），而本地题的 subject_id /
  // knowledge_node_id 存的是**本地 local_id**。如果选中的科目/考点有云端
  // server_id，直接拿去过滤会 0 命中 → 页面回落云端 → 云端也没有本地导入题。
  // 这里先把 wire id 解析回本地 id；解析不到就原样传（兼容纯本地 id）。
  final String? localSubjectId = await _resolveLocalId(
    db,
    'subjects',
    subjectId,
  );
  final String? localNodeId = await _resolveLocalId(
    db,
    'knowledge_nodes',
    knowledgeNodeId,
  );

  // ★ 双 id 匹配：wire id（下拉给的 server_id ?? local_id）与解析出的本地 id
  // 都传给 DAO，避免两者 id 空间不同导致 0 命中。
  AppLogger.instance.info(
    'LOCAL',
    '_resolveLocalId(subjects, $subjectId) → $localSubjectId',
  );
  AppLogger.instance.info(
    'LOCAL',
    '_resolveLocalId(knowledge_nodes, $knowledgeNodeId) → $localNodeId',
  );

  final int available = await dao.countForPractice(
    db,
    userId: userId,
    subjectId: subjectId,
    subjectAltId: localSubjectId,
    knowledgeNodeId: knowledgeNodeId,
    knowledgeNodeAltId: localNodeId,
    source: source,
    requireAnswer: requireAnswer,
  );

  if (available == 0) {
    return LocalPracticePick(
      items: const <LocalPracticeQuestion>[],
      requested: count,
      available: 0,
    );
  }

  // 要 0 道题属于调用方 bug：`count <= 0` 时直接当「没有」处理，
  // 不把 `LIMIT 0` 传下去（那样也能得到空列表，但语义更容易被误读）。
  if (count <= 0) {
    return LocalPracticePick(
      items: const <LocalPracticeQuestion>[],
      requested: count,
      available: available,
    );
  }

  // 不够就按 available 抽 —— 不要 `count > available` 时仍传 count：
  // SQLite 的 LIMIT 会自己截断，但「实际抽到几道」与「用户要几道」就会
  // 在日志里对不上，排查时容易误判成随机性丢题。
  final int take = available < count ? available : count;

  final List<LocalQuestion> rows = await dao.listForPractice(
    db,
    userId: userId,
    subjectId: subjectId,
    subjectAltId: localSubjectId,
    knowledgeNodeId: knowledgeNodeId,
    knowledgeNodeAltId: localNodeId,
    count: take,
    source: source,
    requireAnswer: requireAnswer,
  );

  return LocalPracticePick(
    items: rows.map(LocalPracticeQuestion.fromLocal).toList(growable: false),
    requested: count,
    available: available,
  );
}

/// 把配置页传来的 wire id（`server_id ?? local_id`）解析回本地 `local_id`。
///
/// 两张目录表都有 `server_id` 与 `local_id` 两列，且 QuestionDao 的抽题
/// WHERE 只认 local_id；这里的解析是两者之间唯一的桥。没匹配到时原样返回，
/// 兼容调用方本来就传 local_id 的情况。
Future<String?> _resolveLocalId(
  Database db,
  String table,
  String? wireId,
) async {
  if (wireId == null || wireId.isEmpty) return null;
  final List<Map<String, Object?>> rows = await db.query(
    table,
    columns: <String>['local_id'],
    where: 'server_id = ? OR local_id = ?',
    whereArgs: <Object?>[wireId, wireId],
    limit: 1,
  );
  if (rows.isEmpty) return wireId;
  return rows.first['local_id'] as String? ?? wireId;
}

/// 本地汇总一次练习（不落库、不联网）。
///
/// [answers] 就是作答页手里那批 `PracticeLocalAnswer`（`isCorrect` 三态）。
/// 抽成纯函数式的汇总而不是「提交本地会话」：本轮**不建**本地 practice 表
/// （任务书明确说结果页只要当轮数据），所以这里不该有副作用 ——
/// 页面拿到结果直接 pushReplacement 到结果页即可。
Future<LocalPracticeSubmit> submitPracticeLocally({
  required List<PracticeLocalAnswer> answers,
}) async {
  int correct = 0;
  int wrong = 0;
  int unjudged = 0;
  for (final PracticeLocalAnswer a in answers) {
    if (a.isCorrect == true) {
      correct += 1;
    } else if (a.isCorrect == false) {
      wrong += 1;
    } else {
      unjudged += 1;
    }
  }
  final int total = answers.length;
  // 与后端同一公式：round(correct / total * 1000) / 10，保留一位小数。
  final double accuracy =
      total > 0 ? (correct / total * 1000).round() / 10 : 0.0;

  return LocalPracticeSubmit(
    total: total,
    correct: correct,
    wrong: wrong,
    unjudged: unjudged,
    accuracy: accuracy,
    createdAt: DateTime.now(),
  );
}

/// 某个考试目标下的科目（练习配置页的「科目」一级）。
///
/// 为什么不是直接用 `loadFirstSubject`：那个接口是给「建单页只需要一个科目」
/// 造的，只返回第一门；练习配置页要能选科目，得拿全。这里直接查本地
/// `subjects` 表并翻成 wire 形状（`id` 用 `server_id ?? local_id`），
/// 与 `loadKnowledgeNodes` 的返回形状保持一致，页面不必区分来源。
///
/// 为什么不塞进 `local_queries.dart`：那个文件是别的任务的写作用域（D1 只准动
/// 本文件与三个页面），放这里一样能复用，且语义上它只服务练习配置页。
Future<List<Map<String, Object?>>> loadPracticeSubjects(String examProfileId) async {
  final Database db = await LocalDb.instance.database;
  // m59429 批次2：调用方拿到的考试档案 id 是云端 wire id（`server_id ?? local_id`），
  // 而本地 `subjects.exam_profile_id` 存的是 `exam_profiles.local_id`。
  // 本地新建的档案两者不同 → 不解析就查 0 行，页面回落云端并一直转圈。
  final String? localProfileId =
      await _resolveLocalId(db, 'exam_profiles', examProfileId);
  final List<Map<String, Object?>> rows = await db.query(
    'subjects',
    where: 'exam_profile_id = ?',
    whereArgs: <Object?>[localProfileId ?? examProfileId],
    orderBy: 'created_at ASC, local_id ASC',
  );
  return rows
      .map((Map<String, Object?> row) => <String, Object?>{
            'id': row['server_id'] ?? row['local_id'],
            'name': row['name'],
            'kind': row['kind'],
          })
      .toList(growable: false);
}

/// 本地库是否「一条题都没有」（练习配置页用来区分「空题库」与「还没同步」）。
///
/// 为什么不用 `localHasAnyData()`：那个只要任一业务表非空就为 true ——
/// 有考试目标但一道题都没导入时它也是 true，页面就会把「题库是空的」
/// 当成「有数据」直接显示，用户永远等不到「正在从云同步…」。
Future<bool> localHasAnyQuestion({required String userId}) async {
  final Database db = await LocalDb.instance.database;
  return !await const QuestionDao().isEmptyForUser(db, userId);
}

/// 仅供日志/调试：当前本地库里 `questions` 的总行数。
Future<int> localQuestionCount({required String userId}) async {
  final Database db = await LocalDb.instance.database;
  return const QuestionDao().countByUser(db, userId);
}

/// 本地时间戳（与 DAO 层同一个格式化口径，导出一次方便页面复用）。
String localPracticeNow() => nowIso();

/// 把一次练习会话与逐题作答写进本地库（阶段2b-2）。
///
/// 云端题与本地题走同一条路径：不再调 `PracticeApi.submitSession`。
Future<PracticeSubmitResult> persistPracticeSessionLocally({
  required String userId,
  required String sessionId,
  required List<PracticeLocalAnswer> answers,
  String? subjectId,
  String? knowledgeNodeId,
  String? source,
  List<int?>? durationsMs,
}) async {
  int correct = 0;
  int wrong = 0;
  int unjudged = 0;
  for (final PracticeLocalAnswer a in answers) {
    if (a.isCorrect == true) {
      correct += 1;
    } else if (a.isCorrect == false) {
      wrong += 1;
    } else {
      unjudged += 1;
    }
  }
  final int total = answers.length;
  final double accuracy =
      total > 0 ? (correct / total * 1000).round() / 10 : 0.0;
  final String now = nowIso();

  const PracticeSessionsDao sessionsDao = PracticeSessionsDao();
  const AttemptsDao attemptsDao = AttemptsDao();

  final Database db = await LocalDb.instance.database;
  await db.transaction((Transaction txn) async {
    await sessionsDao.insert(txn, <String, Object?>{
      Col.localId: sessionId,
      Col.serverId: null,
      Col.syncState: SyncState.pendingCreate,
      Col.userId: userId,
      'subject_id': subjectId,
      'knowledge_node_id': knowledgeNodeId,
      'source': source,
      'total': total,
      'correct': correct,
      'wrong': wrong,
      'unjudged': unjudged,
      'accuracy': accuracy,
      Col.createdAt: now,
      Col.updatedAt: now,
      Col.version: 1,
    });
    for (int i = 0; i < answers.length; i += 1) {
      final PracticeLocalAnswer a = answers[i];
      final bool? isCorrect = a.isCorrect;
      final int? durationMs =
          (durationsMs != null && i < durationsMs.length) ? durationsMs[i] : null;
      await attemptsDao.insert(txn, <String, Object?>{
        Col.localId: newLocalId(),
        Col.serverId: null,
        Col.syncState: SyncState.pendingCreate,
        'question_id': a.questionId,
        Col.userId: userId,
        'session_id': sessionId,
        'is_correct': isCorrect == null ? null : (isCorrect ? 1 : 0),
        'duration_ms': durationMs,
        'answer_text': a.userAnswer,
        'grade_meta': a.gradeMeta == null || a.gradeMeta!.isEmpty
            ? null
            : jsonEncode(a.gradeMeta),
        Col.createdAt: now,
        Col.updatedAt: now,
        Col.version: 1,
      });
    }
  });
  kLocalDataRevision.value += 1;
  AppLogger.instance.info(
    'LOCAL',
    'persistPracticeSessionLocally(session: $sessionId, user: $userId, '
        'total: $total, correct: $correct, wrong: $wrong, unjudged: $unjudged)',
  );
  return PracticeSubmitResult(
    sessionId: sessionId,
    total: total,
    correct: correct,
    wrong: wrong,
    unjudged: unjudged,
    accuracy: accuracy,
    createdAt: DateTime.now(),
  );
}

/// 本地练习历史列表（与云端 listSessions 的 20/0 分页默认口径一致）。
Future<List<PracticeSessionSummary>> loadLocalPracticeSessions(
  String userId, {
  int limit = 20,
  int offset = 0,
}) async {
  final Database db = await LocalDb.instance.database;
  final List<Map<String, Object?>> rows =
      await const PracticeSessionsDao().listByUser(
        db,
        userId,
        limit: limit,
        offset: offset,
      );
  return rows.map(_sessionSummaryFromRow).toList(growable: false);
}

PracticeSessionSummary _sessionSummaryFromRow(Map<String, Object?> row) {
  return PracticeSessionSummary(
    id: row[Col.localId]! as String,
    subjectId: row['subject_id'] as String?,
    knowledgeNodeId: row['knowledge_node_id'] as String?,
    source: row['source'] as String?,
    total: (row['total'] as int?) ?? 0,
    correct: (row['correct'] as int?) ?? 0,
    wrong: (row['wrong'] as int?) ?? 0,
    accuracy: (row['accuracy'] as num?)?.toDouble() ?? 0.0,
    createdAt: DateTime.tryParse(row[Col.createdAt] as String? ?? '')?.toLocal(),
  );
}

/// 本地练习详情：会话不存在或不属于 [userId] 时返回 null。
Future<PracticeSessionDetail?> loadLocalPracticeSessionDetail(
  String sessionId,
  String userId,
) async {
  final Database db = await LocalDb.instance.database;
  final List<Map<String, Object?>> sessionRows = await db.query(
    'practice_sessions',
    where: 'local_id = ? AND user_id = ?',
    whereArgs: <Object?>[sessionId, userId],
    limit: 1,
  );
  final Map<String, Object?>? sessionRow =
      sessionRows.isEmpty ? null : sessionRows.first;
  if (sessionRow == null) return null;

  final List<Map<String, Object?>> attemptRows =
      await const AttemptsDao().listBySession(db, sessionId);
  final List<PracticeAnswerRecord> answers = <PracticeAnswerRecord>[];
  for (final Map<String, Object?> a in attemptRows) {
    final String questionId = a['question_id'] as String? ?? '';
    final List<Map<String, Object?>> qRows = await db.query(
      'questions',
      columns: <String>[
        'local_id',
        'server_id',
        'stem',
        'type',
        'options',
        'answer',
        'analysis',
        'user_id',
        'is_official',
      ],
      where: 'server_id = ? OR local_id = ?',
      whereArgs: <Object?>[questionId, questionId],
      limit: 1,
    );
    final Map<String, Object?>? q = qRows.isEmpty ? null : qRows.first;
    final bool isMine = q == null
        ? false
        : (q['user_id'] as String?) == userId ||
            (q['is_official'] as int? ?? 0) == 0;
    final int? rawCorrect = a['is_correct'] as int?;
    answers.add(PracticeAnswerRecord(
      questionId: questionId,
      stem: (q?['stem'] as String?) ?? '',
      type: (q?['type'] as String?) ?? 'choice',
      userAnswer: a['answer_text'] as String?,
      correctAnswer: q?['answer'] as String?,
      analysis: q?['analysis'] as String?,
      isCorrect: rawCorrect == null ? null : rawCorrect != 0,
      durationMs: a['duration_ms'] as int?,
      options: _practiceOptionsFromJson(q?['options']),
      isMine: isMine,
      gradeMeta: a['grade_meta'],
    ));
  }
  return PracticeSessionDetail(
    session: _sessionSummaryFromRow(sessionRow),
    answers: answers,
  );
}

/// questions.options 的 JSON 解析；脏数据降级为空列表而不是让详情页崩掉。
List<PracticeOption> _practiceOptionsFromJson(Object? raw) {
  if (raw == null) return const <PracticeOption>[];
  try {
    final Object? decoded = raw is String ? jsonDecode(raw) : raw;
    if (decoded is! List) return const <PracticeOption>[];
    return decoded
        .map(LocalQuestionOption.fromJson)
        .whereType<LocalQuestionOption>()
        .map((LocalQuestionOption o) => PracticeOption(key: o.key, text: o.text))
        .toList(growable: false);
  } on FormatException {
    return const <PracticeOption>[];
  } on TypeError {
    return const <PracticeOption>[];
  }
}
