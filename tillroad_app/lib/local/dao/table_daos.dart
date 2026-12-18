// 8 张「同步表」的 DAO（本地优先架构 R1）。
//
// 为什么合并在一个文件里（任务书 C1 允许「合并为少量文件」）：
//   这 8 个类的公共 CRUD 全部继承自 [SyncTableDao]，子类只声明表名与主键列，
//   没有独立的业务逻辑。分成 8 个文件会产生 8 个各 15 行、看一眼就懂、但要在
//   目录树里翻 8 次的文件；合并后能一屏看清「本地到底有哪些表、主键是什么」。
//
// 额外方法只加**设计文档里明确要用的**（不多写猜的查询）：
//   · DefectTicketsDao.listByUser —— 设计 §4 列表页要按 user + 状态过滤
//   · DefectTicketsDao.listVerifiable —— 设计 §2.4 验证任务页的候选集
//   · VerificationsDao.findByStageRound —— 设计 §2.3 T6 的重复提交预检
//   · ActionsDao.listByTicket —— 设计 §2.3 T5 详情页读子表

import 'package:sqflite/sqflite.dart';

import 'dao_base.dart';
import 'local_meta_dao.dart';
import 'pending_operations_dao.dart';
import 'practice_dao.dart' show AttemptsDao, PracticeSessionsDao;
import 'question_dao.dart';
import 'sync_table_dao.dart';

/// T1 `exam_profiles`。
class ExamProfilesDao extends SyncTableDao {
  const ExamProfilesDao() : super(table: 'exam_profiles', primaryKey: Col.localId);
  /// 按展示 id（server_id 或 local_id）删除一条考试目标。
  ///
  /// 页面拿到的是 wire id（`server_id ?? local_id`），本地行的主键却是 local_id，
  /// 所以两条键都要认，否则云端下发的档案在本地删不掉。
  Future<int> deleteByIdentity(DatabaseExecutor db, String id) {
    return db.delete(
      table,
      where: '${Col.localId} = ? OR ${Col.serverId} = ?',
      whereArgs: <Object?>[id, id],
    );
  }
}

/// T2 `subjects`。
class SubjectsDao extends SyncTableDao {
  const SubjectsDao() : super(table: 'subjects', primaryKey: Col.localId);

  /// 按考点档案列科目（设计 §2.3 T2 的 idx_sub_ep）。
  Future<List<Map<String, Object?>>> listByProfile(DatabaseExecutor db, String examProfileId) {
    return list(
      db,
      query: LocalQuery(
        where: <String, Object?>{'exam_profile_id': examProfileId},
        orderBy: 'created_at ASC, local_id ASC',
      ),
    );
  }
  /// 级联删除某档案下的全部科目，返回受影响行数。
  Future<int> deleteByProfile(DatabaseExecutor db, String examProfileId) {
    return db.delete(
      table,
      where: 'exam_profile_id = ?',
      whereArgs: <Object?>[examProfileId],
    );
  }
}

/// T3 `knowledge_nodes`。
class KnowledgeNodesDao extends SyncTableDao {
  const KnowledgeNodesDao() : super(table: 'knowledge_nodes', primaryKey: Col.localId);

  /// 按科目列考点（设计 §2.3 T3 的 idx_kn_subject）。
  Future<List<Map<String, Object?>>> listBySubject(DatabaseExecutor db, String subjectId) {
    return list(
      db,
      query: LocalQuery(
        where: <String, Object?>{'subject_id': subjectId},
        orderBy: 'created_at ASC, local_id ASC',
      ),
    );
  }
  /// 级联删除给出的一组科目下的全部考点（空列表直接返回 0）。
  ///
  /// 一次 `IN (...)` 完成，避免逐条 delete 在科目多时反复往返；
  /// [subjectIds] 是 `subjects.local_id` 集合（m61546 起 `subject_id` 存 local_id）。
  Future<int> deleteBySubjectIds(DatabaseExecutor db, List<String> subjectIds) async {
    if (subjectIds.isEmpty) return 0;
    final String placeholders =
        List<String>.filled(subjectIds.length, '?').join(', ');
    return db.delete(
      table,
      where: 'subject_id IN ($placeholders)',
      whereArgs: subjectIds,
    );
  }
}

/// T4 `defect_tickets`（核心表）。
class DefectTicketsDao extends SyncTableDao {
  const DefectTicketsDao()
      : super(table: 'defect_tickets', primaryKey: Col.localId);

  /// 按用户 + 可选状态集合列出缺陷单。
  ///
  /// 排序**必须**是 `created_at ASC, local_id ASC`：服务端 `listByUser` 就是
  /// `ORDER BY dt.created_at ASC, dt.id ASC`（`server/repositories/defect_tickets.mjs:222`），
  /// 本地换顺序会导致「刚同步完列表跳一下」（设计 §2.3 T4 的说明）。
  Future<List<Map<String, Object?>>> listByUser(
    DatabaseExecutor db,
    String userId, {
    List<String>? statuses,
    int? limit,
    int? offset,
  }) async {
    // 局部变量承接非空集合：`statuses!` 在闭包/三元里会被提升失效，
    // 先解包成局部 final 后 where 与 args 都能直接用，不必到处加 `!`。
    final List<String>? statusList = statuses;
    final bool hasStatuses = statusList != null && statusList.isNotEmpty;
    final String where = hasStatuses
        ? '${Col.userId} = ? AND ${Col.status} IN (${List<String>.filled(statusList.length, '?').join(', ')})'
        : '${Col.userId} = ?';
    final List<Object?> args = <Object?>[
      userId,
      if (statusList != null) ...statusList,
    ];
    return db.query(
      table,
      where: where,
      whereArgs: args,
      orderBy: 'created_at ASC, local_id ASC',
      limit: limit,
      offset: offset,
    );
  }

  /// 验证任务页的候选集：状态属于 V1/V2/V3（设计 §2.4 的「进行中」定义）。
  ///
  /// 只做**状态筛选**，不在这里算 urgency——窗口天数与当前时间有关，
  /// 属于派生层（R2 的 `verification_window.dart`）。
  Future<List<Map<String, Object?>>> listVerifiable(DatabaseExecutor db, String userId) {
    return listByUser(
      db,
      userId,
      statuses: const <String>['V1', 'V2', 'V3'],
    );
  }

  /// 未关闭单的归因分布：`{error_layer: count}`（R2 首页「缺陷分布」用）。
  ///
  /// 口径**逐字对齐**后端 `defectStats`（`server/repositories/defect_tickets.mjs:250`）：
  ///   · 只计未关闭（`status <> 'CLOSED'`）；
  ///   · 空串/纯空白归到 `unclassified`（服务端的 `UNCLASSIFIED_LAYER`）；
  ///   · `count DESC, layer ASC` —— 第二键是必需的，否则同数的行顺序不定，
  ///     首页那四行每刷一次就会换位置。
  Future<Map<String, int>> countOpenByLayer(DatabaseExecutor db, String userId) async {
    final List<Map<String, Object?>> rows = await db.rawQuery(
      '''SELECT COALESCE(NULLIF(TRIM(error_layer), ''), 'unclassified') AS layer,
              COUNT(*) AS n
         FROM $table
        WHERE ${Col.userId} = ? AND ${Col.status} <> 'CLOSED'
        GROUP BY 1
        ORDER BY n DESC, 1 ASC''',
      <Object?>[userId],
    );
    final Map<String, int> out = <String, int>{};
    for (final Map<String, Object?> row in rows) {
      final Object? layer = row['layer'];
      final Object? n = row['n'];
      if (layer is String && n is int) out[layer] = n;
    }
    return out;
  }

  /// 待验证单 + 本地算出的「进入当前验证阶段时间」。
  ///
  /// 为什么需要它：urgency 的起点不是 `updated_at`，而是「上一次通过验证的时间」。
  /// 后端用 `ENTERED_AT_SQL`（`server/repositories/defect_tickets.mjs:352`）做这件事，
  /// 本地必须同口径复现，否则「云端说还剩 1 天、本地说已逾期」——
  /// 这是设计 §6.4 R-7 明确列出的风险。
  ///
  /// 取法（与后端一致）：
  ///   · V2 → 本 round 的 V1 `pass` 记录 `created_at`；
  ///   · V3 → 本 round 的 V2 `pass` 记录 `created_at`；
  ///   · V1（或上一阶段还没记录）→ 退化用 `updated_at`。
  /// 退化的偏差方向是「晚报而不误报逾期」：刚进 V1 时 updated_at 最接近真实时点。
  ///
  /// 返回的每行额外带 `entered_at`（ISO 8601 UTC 字符串，永不为 null）。
  Future<List<Map<String, Object?>>> listVerifiableWithEnteredAt(
    DatabaseExecutor db,
    String userId,
  ) async {
    return db.rawQuery(
      '''SELECT dt.*,
               COALESCE(
                 (SELECT v.created_at
                    FROM verifications v
                   WHERE v.defect_ticket_local_id = dt.local_id
                     AND v.round = dt.verification_round
                     AND v.result = 'pass'
                     AND v.stage = CASE dt.status
                                     WHEN 'V2' THEN 'V1'
                                     WHEN 'V3' THEN 'V2'
                                   END
                   ORDER BY v.created_at DESC, v.local_id DESC
                   LIMIT 1),
                 dt.updated_at
               ) AS entered_at
          FROM $table dt
         WHERE dt.${Col.userId} = ?
           AND dt.${Col.status} IN ('V1', 'V2', 'V3')
         ORDER BY dt.created_at ASC, dt.local_id ASC''',
      <Object?>[userId],
    );
  }

  /// v5 第二轮：按本地题目 id 反查关联缺陷单（删题级联 Q3 用）。
  Future<List<Map<String, Object?>>> listByQuestionLocalId(
    DatabaseExecutor db,
    String questionLocalId,
  ) {
    return db.query(
      table,
      where: 'question_local_id = ?',
      whereArgs: <Object?>[questionLocalId],
      orderBy: 'created_at ASC, local_id ASC',
    );
  }

  /// 阶段6-B B3：题目「已归因」徽标 —— 按 wire id 找最近一条缺陷单。
  ///
  /// 练习/历史里的 question_id 可能是 server_id 或 local_id，而老单只写了
  /// question_id（云端 id）；两列都认，取 created_at 最近的一条（同秒按
  /// local_id 倒序）。返回 `server_id ?? local_id`，与 local_queries.dart 的
  /// _ticketFromRow 同口径，供页面 loadDefectTicketById 二次加载详情。
  Future<String?> latestTicketIdByQuestion(
    DatabaseExecutor db,
    String userId,
    String questionWireId,
  ) async {
    final List<Map<String, Object?>> rows = await db.rawQuery(
      '''SELECT local_id, server_id
           FROM $table
          WHERE ${Col.userId} = ?
            AND (question_local_id = ? OR question_id = ?)
          ORDER BY created_at DESC, local_id DESC
          LIMIT 1''',
      <Object?>[userId, questionWireId, questionWireId],
    );
    if (rows.isEmpty) return null;
    final Object? id = rows.first[Col.serverId] ?? rows.first[Col.localId];
    return id == null ? null : '$id';
  }


  /// v5 第二轮：一次性写入本地题 id + 四列题面快照。
  ///
  /// 用 `update(where: local_id)` 而不是 [SyncTableDao.update]：后者按主键更新，
  /// 但这里的列集合是固定的 5 列，直接写 SQL 更直观。返回受影响行数。
  Future<int> writeSnapshots(
    DatabaseExecutor db,
    String localId, {
    required String questionLocalId,
    required String stemSnapshot,
    required String optionsSnapshot,
    required String answerSnapshot,
    required String questionTypeSnapshot,
  }) {
    return db.update(
      table,
      <String, Object?>{
        'question_local_id': questionLocalId,
        'stem_snapshot': stemSnapshot,
        'options_snapshot': optionsSnapshot,
        'answer_snapshot': answerSnapshot,
        'question_type_snapshot': questionTypeSnapshot,
      },
      where: '${Col.localId} = ?',
      whereArgs: <Object?>[localId],
    );
  }

  /// v5 第二轮：读取题面快照（缺列时按空处理，兼容 v4 老行）。
  Future<QuestionSnapshotRow?> readSnapshot(
    DatabaseExecutor db,
    String localId,
  ) async {
    final List<Map<String, Object?>> rows = await db.query(
      table,
      columns: <String>[
        'question_local_id',
        'stem_snapshot',
        'options_snapshot',
        'answer_snapshot',
        'question_type_snapshot',
        'question_id',
      ],
      where: '${Col.localId} = ?',
      whereArgs: <Object?>[localId],
      limit: 1,
    );
    if (rows.isEmpty) return null;
    final Map<String, Object?> row = rows.first;
    return QuestionSnapshotRow(
      questionLocalId: row['question_local_id'] as String?,
      stem: row['stem_snapshot'] as String?,
      options: row['options_snapshot'] as String?,
      answer: row['answer_snapshot'] as String?,
      questionType: row['question_type_snapshot'] as String?,
      legacyQuestionId: row['question_id'] as String?,
    );
  }
}

/// v5 第二轮：缺陷单的题面快照（四列 + 本地题 id + 旧云端 id 回落）。
class QuestionSnapshotRow {
  const QuestionSnapshotRow({
    this.questionLocalId,
    this.stem,
    this.options,
    this.answer,
    this.questionType,
    this.legacyQuestionId,
  });

  final String? questionLocalId;
  final String? stem;
  final String? options;
  final String? answer;
  final String? questionType;
  final String? legacyQuestionId;

  /// 四列快照是否至少写了题面（快照存在判定）。
  bool get hasSnapshot => stem != null && stem!.isNotEmpty;
}

/// T5 `actions`。
class ActionsDao extends SyncTableDao {
  const ActionsDao() : super(table: 'actions', primaryKey: Col.localId);

  /// 按缺陷单列动作（设计 §2.3 T5 的 idx_act_ticket）。
  ///
  /// 父键是 `defect_ticket_local_id`（不是 server_id），这样离线建单时
  /// 子行无需等云端回填 server_id 就能落库。
  Future<List<Map<String, Object?>>> listByTicket(
    DatabaseExecutor db,
    String defectTicketLocalId,
  ) {
    return list(
      db,
      query: LocalQuery(
        where: <String, Object?>{Col.defectTicketLocalId: defectTicketLocalId},
        orderBy: 'created_at ASC, local_id ASC',
      ),
    );
  }

  /// v5 第二轮：级联删除某张缺陷单名下的全部动作（Q3）。
  Future<int> deleteByTicketLocalId(
    DatabaseExecutor db,
    String defectTicketLocalId,
  ) {
    return db.delete(
      table,
      where: '${Col.defectTicketLocalId} = ?',
      whereArgs: <Object?>[defectTicketLocalId],
    );
  }
}

/// T6 `verifications`。
class VerificationsDao extends SyncTableDao {
  const VerificationsDao() : super(table: 'verifications', primaryKey: Col.localId);

  /// 按缺陷单列验证记录（同一 round 内的多 stage 会一起返回）。
  Future<List<Map<String, Object?>>> listByTicket(
    DatabaseExecutor db,
    String defectTicketLocalId,
  ) {
    return list(
      db,
      query: LocalQuery(
        where: <String, Object?>{Col.defectTicketLocalId: defectTicketLocalId},
        orderBy: 'round ASC, stage ASC, created_at ASC',
      ),
    );
  }

  /// 查「同单 + 同 stage + 同 round」的唯一一条。
  ///
  /// 云端 `idx_ver_dt_stage` 是唯一索引，重复提交返回 409（`submitVerification`
  /// 在 `server/repositories/defect_tickets.mjs:603`）。本地提前查一次，
  /// 让 R2 的提交表单能在发请求前就拦下重复（设计 §2.3 T6 的说明）。
  Future<Map<String, Object?>?> findByStageRound(
    DatabaseExecutor db,
    String defectTicketLocalId,
    String stage,
    int round,
  ) async {
    final List<Map<String, Object?>> rows = await db.query(
      table,
      where:
          '${Col.defectTicketLocalId} = ? AND ${Col.stage} = ? AND ${Col.round} = ?',
      whereArgs: <Object?>[defectTicketLocalId, stage, round],
      limit: 1,
    );
    return rows.isEmpty ? null : rows.first;
  }

  /// v5 第二轮：级联删除某张缺陷单名下的全部验证记录（Q3）。
  Future<int> deleteByTicketLocalId(
    DatabaseExecutor db,
    String defectTicketLocalId,
  ) {
    return db.delete(
      table,
      where: '${Col.defectTicketLocalId} = ?',
      whereArgs: <Object?>[defectTicketLocalId],
    );
  }
}

/// T8 `mock_exams`（主键是 `server_id`：卷子永远在云端创建）。
class MockExamsDao extends SyncTableDao {
  const MockExamsDao() : super(table: 'mock_exams', primaryKey: Col.serverId);

  /// 按考点档案列卷子，新的在前（对齐服务端 `ORDER BY created_at DESC, id DESC`）。
  Future<List<Map<String, Object?>>> listByProfile(
    DatabaseExecutor db,
    String examProfileId, {
    int? limit,
    int? offset,
  }) {
    return list(
      db,
      query: LocalQuery(
        where: <String, Object?>{'exam_profile_id': examProfileId},
        orderBy: 'created_at DESC, server_id DESC',
        limit: limit,
        offset: offset,
      ),
    );
  }
}

/// T9 `review_cycles`（主键是 `server_id`：复盘在云端生成）。
class ReviewCyclesDao extends SyncTableDao {
  const ReviewCyclesDao() : super(table: 'review_cycles', primaryKey: Col.serverId);

  /// 按用户列复盘周期，新的在前（对齐服务端 `ORDER BY period DESC, created_at DESC`）。
  Future<List<Map<String, Object?>>> listByUser(
    DatabaseExecutor db,
    String userId, {
    int? limit,
    int? offset,
  }) {
    return list(
      db,
      query: LocalQuery(
        where: <String, Object?>{Col.userId: userId},
        orderBy: 'period DESC, created_at DESC, server_id DESC',
        limit: limit,
        offset: offset,
      ),
    );
  }
}

/// 全部同步表 DAO 的聚合入口。
///
/// 用途：R3 的对账要遍历所有表（`for (final dao in LocalDaos.all)`），
/// 测试也要一次拿到全部 DAO 做 CRUD 覆盖。单例化避免每次 new。
class LocalDaos {
  LocalDaos._();

  static const ExamProfilesDao examProfiles = ExamProfilesDao();

  /// 删除一套考试目标（exam_profiles → subjects → knowledge_nodes）的纯本地级联。
  ///
  /// [profileId] 可以是云端 wire id（server_id）或本地 local_id：先按
  /// `local_id = ? OR server_id = ?` 解析真实 local_id 后再逐层删除。
  /// 子表外键历史上存过云端 id、m61546 起统一存 local_id，因此查询时两套 id
  /// 都带上，避免「首填下来的行」漏删。
  /// 返回 false 表示本地没有这条目标，调用方据此提示；
  /// 本方法**不**动 [kLocalDataRevision]（那在 local/first_fill.dart）——
  /// 由调用方在事务成功后 +1，保证一次用户操作只通知一次。
  static Future<bool> deleteExamProfileCascade(
    DatabaseExecutor db,
    String profileId,
  ) async {
    final List<Map<String, Object?>> profileRows = await db.query(
      'exam_profiles',
      columns: <String>[Col.localId, Col.serverId],
      where: '${Col.localId} = ? OR ${Col.serverId} = ?',
      whereArgs: <Object?>[profileId, profileId],
      limit: 1,
    );
    if (profileRows.isEmpty) return false;

    final String localProfileId = '${profileRows.first[Col.localId]}';
    final Object? serverIdRaw = profileRows.first[Col.serverId];
    final Set<String> profileIds = <String>{localProfileId};
    if (serverIdRaw != null && '$serverIdRaw'.isNotEmpty) {
      profileIds.add('$serverIdRaw');
    }
    final String inClause =
        List<String>.filled(profileIds.length, '?').join(', ');

    final List<Map<String, Object?>> subjectRows = await db.query(
      'subjects',
      columns: <String>[Col.localId, Col.serverId],
      where: 'exam_profile_id IN ($inClause)',
      whereArgs: profileIds.toList(growable: false),
    );
    final Set<String> subjectIds = <String>{};
    for (final Map<String, Object?> row in subjectRows) {
      final Object? localId = row[Col.localId];
      final Object? serverId = row[Col.serverId];
      if (localId != null) subjectIds.add('$localId');
      if (serverId != null && '$serverId'.isNotEmpty) {
        subjectIds.add('$serverId');
      }
    }

    await knowledgeNodes.deleteBySubjectIds(
      db,
      subjectIds.toList(growable: false),
    );
    for (final String id in profileIds) {
      await subjects.deleteByProfile(db, id);
    }
    await examProfiles.delete(db, localProfileId);
    return true;
  }
  static const SubjectsDao subjects = SubjectsDao();
  static const KnowledgeNodesDao knowledgeNodes = KnowledgeNodesDao();
  static const DefectTicketsDao defectTickets = DefectTicketsDao();
  static const ActionsDao actions = ActionsDao();
  static const VerificationsDao verifications = VerificationsDao();
  static const MockExamsDao mockExams = MockExamsDao();
  static const ReviewCyclesDao reviewCycles = ReviewCyclesDao();

  /// v7 练习本地表（阶段2a）：**不进 [all]**——还不是云端投影，
  /// 阶段3 接同步时再决定是否纳入对账。
  static const PracticeSessionsDao practiceSessions = PracticeSessionsDao();
  static const AttemptsDao attempts = AttemptsDao();

  /// 全部 8 张同步表的 DAO（不含 local_meta / pending_operations / questions，
  /// 它们不是「云端表的投影」，方法签名也不同）。
  static const List<SyncTableDao> all = <SyncTableDao>[
    examProfiles,
    subjects,
    knowledgeNodes,
    defectTickets,
    actions,
    verifications,
    mockExams,
    reviewCycles,
  ];

  /// T7 `questions`（本地题库，v3）。
  ///
  /// **刻意不放进 [all]**：`all` 的语义是「云端表的本地投影」——
  /// [clearLocalCache] 与账号切换会遍历它整批清空。题目是用户自己导入的
  /// 主数据（`local_import.dart` 只在本地生成，离线也能创建），
  /// 跟着「清缓存」一起消失是不可接受的。清题必须走显式入口
  /// （[QuestionDao.archive] 软删，或按 user_id 定向删）。
  static const QuestionDao questions = QuestionDao();

  /// T10 写队列（不实现推送，推送在 R4）。
  static const PendingOperationsDao pending = PendingOperationsDao();

  /// T11 替代品 local_meta（key/value 水位）。
  static const LocalMetaDao meta = LocalMetaDao();
}
