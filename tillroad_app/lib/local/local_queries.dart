// 本地读查询：把本地表行拼成页面直接能用的模型（本地优先架构 R2）。
//
// 为什么单独一个文件、而不把这些 JOIN 塞进 DAO：
//   DAO 层是「一张表 → 行」的机械 CRUD（R1 的约定，会被 R3 对账复用）；
//   这里是「多表拼装 + 派生计算」，属于页面视图层的一部分。分开后
//   R3 想改同步逻辑时不会误伤页面模型，页面改展示时也不会动到 DAO。
//
// 三条铁律（与 docs/local-first-design.md §2.4 一致）：
//   1. 派生数据（urgency / 摘要 / 分布）**全部本地复算**，不再请求云端。
//      urgency 必须用 [computeUrgency]，与 `server/verify_window.mjs` 同一套公式。
//   2. 展示字段（考点名 / 科目名）用 LEFT JOIN 本地目录表得到；
//      考点尚未同步时回落成「考点 <id 前 8 位>」，与 `_ticketFromJson` 的兜底一致。
//   3. 返回 null 表示「本地还没有任何数据」，与「确实查不到」区分开——
//      页面据此决定显示加载态（首次填充未完成）还是空状态（任务书 C5）。

import 'package:sqflite/sqflite.dart';

import '../api/verification_api.dart';
import '../mock/defects_mock.dart';
import '../logging/app_logger.dart';
import 'dao/dao_base.dart';
import 'dao/sync_table_dao.dart';
import 'dao/table_daos.dart';
import 'first_fill.dart';
import 'local_db.dart';
import 'write_queue.dart' show newLocalId;
import 'verify_window.dart';
import 'dao/question_dao.dart' show LocalQuestion, QuestionDao;
import 'dao/defect_questions_dao.dart'
    show DefectQuestionsDao, LocalDefectQuestion;
import '../api/defect_api.dart' show DefectLinkedQuestion;

import 'question_snapshot.dart';

// 值转换 helper（与 dao_base.toLocalValue 约定一致）。
// 阶段3 精简 first_fill.dart 后这些 helper 从那里移出，改由本文件自带，
// 避免读查询依赖一个已经只剩版本号/水位的模块。
String? text(Object? value) {
  if (value == null) return null;
  final String s = '$value'.trim();
  return s.isEmpty ? null : s;
}

int? asInt(Object? value, int? fallback) {
  if (value is int) return value;
  if (value is num) return value.round();
  if (value is String) return int.tryParse(value.trim()) ?? fallback;
  return fallback;
}

/// 本地是否已经有可展示的数据（任一业务表非空）。
///
/// 页面在「false 且首次填充未完成」时显示加载态，而不是「暂无缺陷单」——
/// 那是把「还没同步下来」误报成「你确实没有数据」。
Future<bool> localHasAnyData() async {
  final Database db = await LocalDb.instance.database;
  for (final SyncTableDao dao in LocalDaos.all) {
    if (await dao.count(db) > 0) return true;
  }
  return false;
}

/// T1：取当前生效的考试目标（服务端 `status = 'active'` 优先，否则取第一条）。
Future<Map<String, Object?>?> loadActiveExamProfile(String userId) async {
  final Database db = await LocalDb.instance.database;
  final List<Map<String, Object?>> rows = await db.query(
    'exam_profiles',
    where: '${Col.userId} = ?',
    whereArgs: <Object?>[userId],
    // 倒序：同名「生效中」的目标可能有多个（m27163 A1④ 允许新建自定义目标），
    // 新的排在前面 —— 刚建完的目标要能在首页立刻看到，而不是永远显示最老那个。
    orderBy: 'created_at DESC, local_id DESC',
  );
  if (rows.isEmpty) return null;
  for (final Map<String, Object?> row in rows) {
    if (text(row['status']) == 'active') return _profileToWire(row);
  }
  return _profileToWire(rows.first);
}

/// T1b：取**全部**考试目标（首页卡片堆叠用，m29656 任务 B）。
///
/// 与 [loadActiveExamProfile] 的差别：那个只返回「一张」（首页原本只显示倒计时），
/// 这个返回列表，让首页能堆叠展示多个考试目标并左右滑动切换。
///
/// 排序规则与单条版保持一致：active 优先、其余按新建时间倒序。
/// 不用 `ORDER BY status`（`status` 是文本，'archived' < 'active' 会让
/// archived 排前面）—— 在 Dart 里按 active 分组更直白。
Future<List<Map<String, Object?>>> loadExamProfiles(String userId) async {
  final Database db = await LocalDb.instance.database;
  final List<Map<String, Object?>> rows = await db.query(
    'exam_profiles',
    where: '${Col.userId} = ?',
    whereArgs: <Object?>[userId],
    orderBy: 'created_at DESC, local_id DESC',
  );
  if (rows.isEmpty) return const <Map<String, Object?>>[];
  final List<Map<String, Object?>> active = <Map<String, Object?>>[];
  final List<Map<String, Object?>> others = <Map<String, Object?>>[];
  for (final Map<String, Object?> row in rows) {
    (text(row['status']) == 'active' ? active : others).add(
      _profileToWire(row),
    );
  }
  return <Map<String, Object?>>[...active, ...others];
}

/// 把本地行翻成页面期望的 JSON 形状（`target_label` / `exam_date`），
/// 这样 `home_page` 不必区分「数据来自本地」还是「来自云端」。
Map<String, Object?> _profileToWire(Map<String, Object?> row) =>
    <String, Object?>{
      'id': row['server_id'] ?? row['local_id'],
      'target_label': row['target_label'],
      'exam_date': row['exam_date'],
      'target_score': row['target_score'],
      'status': row['status'],
      // m29656：长按编辑要回填表单，下面几列本地表里有但原来没映射。
      // `exam_type_custom` 不在本地表里（local_schema 没这列），所以仍拿不到；
      // 编辑页只在「用户真的改了这一项」时才会把这个键写回去。
      'exam_type': row['exam_type'],
      'daily_minutes': row['daily_minutes'],
      'source_scope': row['source_scope'],
      'version': row['version'],
    };

/// T2：取某个考试目标下的第一个科目（建单页需要）。
///
/// 建单只需要「哪个科目」，列表页目前也只支持选第一个科目，所以不再提供
/// `loadSubjects` 全量接口 —— 等真的要做科目选择器时再加。
Future<Map<String, Object?>?> loadFirstSubject(String examProfileId) async {
  final Database db = await LocalDb.instance.database;
  // m59429 批次2：与 loadPracticeSubjects 同源 —— 档案 id 可能是云端 wire id，
  // 而 subjects.exam_profile_id 存的是本地 local_id，不解析就查不到科目。
  final List<Map<String, Object?>> profileRows = await db.query(
    'exam_profiles',
    columns: <String>['local_id'],
    where: 'server_id = ? OR local_id = ?',
    whereArgs: <Object?>[examProfileId, examProfileId],
    limit: 1,
  );
  final String localProfileId = profileRows.isEmpty
      ? examProfileId
      : (profileRows.first['local_id'] as String? ?? examProfileId);
  final List<Map<String, Object?>> rows = await db.query(
    'subjects',
    where: 'exam_profile_id = ?',
    whereArgs: <Object?>[localProfileId],
    orderBy: 'created_at ASC, local_id ASC',
    limit: 1,
  );
  if (rows.isEmpty) return null;
  final Map<String, Object?> row = rows.first;
  return <String, Object?>{
    'id': row['server_id'] ?? row['local_id'],
    'name': row['name'],
    'kind': row['kind'],
  };
}

/// T3：某科目下的考点（建单页的下拉选项）。
///
/// 返回形状对齐云端 `GET /subjects/:id/knowledge-nodes` 的 items：
/// `{id, title, freq_tag, parent_id}`，这样页面不必区分来源。
Future<List<Map<String, Object?>>> loadKnowledgeNodes(String subjectId) async {
  final Database db = await LocalDb.instance.database;
  // m59429 批次2：`subjectId` 可能是 wire id（`server_id ?? local_id`），
  // 而 `knowledge_nodes.subject_id` 存的是 `subjects.local_id`。
  // 本地新建的科目两者不同 → 先解析，查不到再按原值兜底。
  final List<Map<String, Object?>> subjectRows = await db.query(
    'subjects',
    columns: <String>['local_id'],
    where: 'server_id = ? OR local_id = ?',
    whereArgs: <Object?>[subjectId, subjectId],
    limit: 1,
  );
  final String localSubjectId = subjectRows.isEmpty
      ? subjectId
      : (subjectRows.first['local_id'] as String? ?? subjectId);
  final List<Map<String, Object?>> rows = await db.query(
    'knowledge_nodes',
    where: 'subject_id = ?',
    whereArgs: <Object?>[localSubjectId],
    orderBy: 'created_at ASC, local_id ASC',
  );
  return rows
      .map(
        (Map<String, Object?> row) => <String, Object?>{
          'id': row['server_id'] ?? row['local_id'],
          'title': row['title'],
          'freq_tag': row['freq_tag'],
          'parent_id': row['parent_id'],
          'version': row['version'] ?? 1,
          'weight_to_target': row['weight_to_target'] ?? 0,
        },
      )
      .toList();
}

/// 新建考点成功后把云端返回的行同步写本地 `knowledge_nodes`。
///
/// 阶段2b-1（F1）：页面只 POST 云端会让本地考点表永远缺新建节点，
/// 而导入页的考点 chip 读本地表（[loadKnowledgeNodes]）。把这段写库逻辑
/// 放在本地查询层，页面调用、测试也能独立验证。
///
/// [subjectId] / [parentId] 是云端 wire id（可能是 server_id）；本地表的
/// `subject_id` / `parent_id` 存的是 local_id，必须先解析，否则
/// [loadKnowledgeNodes] 按 local_subject_id 过滤时查不到。
/// 写本地失败只记 warn、不向外抛（不打断已成功的云端创建）。
Future<void> syncCreatedKnowledgeNodeLocally(
  Database db, {
  required String subjectId,
  required String title,
  required String freqTag,
  required double? weight,
  required String? parentId,
  required Object? raw,
}) async {
  try {
    final String? cloudId = raw is Map ? (raw['id'] as String?)?.trim() : null;
    final List<Map<String, Object?>> subjectRows = await db.query(
      'subjects',
      columns: <String>['local_id'],
      where: 'server_id = ? OR local_id = ?',
      whereArgs: <Object?>[subjectId, subjectId],
      limit: 1,
    );
    final String localSubjectId = subjectRows.isEmpty
        ? subjectId
        : '${subjectRows.first['local_id']}';
    String? localParentId;
    if (parentId != null && parentId.isNotEmpty) {
      final List<Map<String, Object?>> parentRows = await db.query(
        'knowledge_nodes',
        columns: <String>['local_id'],
        where: 'server_id = ? OR local_id = ?',
        whereArgs: <Object?>[parentId, parentId],
        limit: 1,
      );
      localParentId = parentRows.isEmpty
          ? parentId
          : '${parentRows.first['local_id']}';
    }
    final String localId = (cloudId != null && cloudId.isNotEmpty)
        ? cloudId
        : newLocalId();
    final String? serverId = (cloudId != null && cloudId.isNotEmpty)
        ? cloudId
        : null;
    final String now = nowIso();
    await const KnowledgeNodesDao().insert(db, <String, Object?>{
      Col.localId: localId,
      Col.serverId: serverId,
      Col.syncState: serverId == null
          ? SyncState.pendingCreate
          : SyncState.synced,
      'subject_id': localSubjectId,
      'title': title,
      'parent_id': localParentId,
      'freq_tag': freqTag,
      'weight_to_target': weight ?? 0,
      Col.createdAt: now,
      Col.updatedAt: now,
      Col.version: 1,
    });
    kLocalDataRevision.value++;
    AppLogger.instance.info('LOCAL', '创建考点「$title」→ 同步写本地 $localId');
  } catch (e) {
    AppLogger.instance.warn('LOCAL', '创建考点「$title」同步写本地失败：$e');
  }
}

/// T4：缺陷单列表（带考点/科目名、动作、当前 round 的验证结果）。
///
/// [statuses] 为空表示全部；排序与云端一致（`created_at ASC, local_id ASC`）。
Future<List<DefectTicket>> loadDefectTickets(
  String userId, {
  List<String>? statuses,
}) async {
  final Database db = await LocalDb.instance.database;
  final List<String>? statusList = statuses;

  final String where = statusList != null && statusList.isNotEmpty
      ? 'dt.${Col.userId} = ? AND dt.${Col.status} IN (${List<String>.filled(statusList.length, '?').join(', ')})'
      : 'dt.${Col.userId} = ?';
  final List<Object?> args = <Object?>[
    userId,
    if (statusList != null) ...statusList,
  ];

  final List<Map<String, Object?>> rows = await db.rawQuery('''SELECT dt.*,
              kn.title   AS knowledge_node_title,
              kn.freq_tag AS knowledge_node_freq_tag,
              sub.name   AS subject_name
         FROM defect_tickets dt
         LEFT JOIN knowledge_nodes kn ON kn.local_id = dt.knowledge_node_id
         LEFT JOIN subjects sub       ON sub.local_id = kn.subject_id
        WHERE $where
        ORDER BY dt.created_at ASC, dt.local_id ASC''', args);
  if (rows.isEmpty) return const <DefectTicket>[];

  final List<String> ticketIds = rows
      .map((Map<String, Object?> r) => r['local_id']! as String)
      .toList(growable: false);

  // 一次取回所有子行再在内存分组：N+1 查询在 100 单 × 3 子表上就是 300 次往返。
  final Map<String, List<Map<String, Object?>>> verifications = await _groupBy(
    db,
    'verifications',
    ticketIds,
  );
  final Map<String, List<Map<String, Object?>>> actions = await _groupBy(
    db,
    'actions',
    ticketIds,
  );

  return rows
      .map(
        (Map<String, Object?> r) => _ticketFromRow(
          r,
          verifications[r['local_id']] ?? const <Map<String, Object?>>[],
          actions[r['local_id']] ?? const <Map<String, Object?>>[],
          // 列表页不展示关联题目，传空即可；详情页走 loadDefectTicketById。
          const <DefectLinkedQuestion>[],
        ),
      )
      .toList(growable: false);
}

/// T4-b：**按 id 取单张**（详情页用）。
///
/// R4b 修缺口 3（列表与详情状态不一致）：
/// 详情页原来调 `loadDefectTickets(userId)` 拿全量再按 `t.id == id` 在内存里找，
/// 而 `t.id` 是 `server_id ?? local_id`。三处会因此对不上：
///   1. 离线新建的单 `server_id` 还是 null，`t.id` 是 `local_id`；
///   2. 云端详情回填后 `widget.ticket.id` 变成了 `server_id`，本地行的 `server_id`
///      还没回填（等推送成功），于是 `t.id` 是 `local_id`；
///   3. 推送成功后本地行的 `server_id` 有了值，`t.id` 变成 `server_id`，而页面
///      还拿着旧的 `local_id`。
/// 所以这里**两个列都当 id 匹配**。
Future<DefectTicket?> loadDefectTicketById(String userId, String id) async {
  final Database db = await LocalDb.instance.database;
  final List<Map<String, Object?>> rows = await db.rawQuery(
    '''SELECT dt.*,
              kn.title   AS knowledge_node_title,
              kn.freq_tag AS knowledge_node_freq_tag,
              sub.name   AS subject_name
         FROM defect_tickets dt
         LEFT JOIN knowledge_nodes kn ON kn.local_id = dt.knowledge_node_id
         LEFT JOIN subjects sub       ON sub.local_id = kn.subject_id
        WHERE dt.${Col.userId} = ?
          AND (dt.${Col.localId} = ? OR dt.${Col.serverId} = ?)
        ORDER BY dt.created_at ASC, dt.local_id ASC
        LIMIT 1''',
    <Object?>[userId, id, id],
  );
  if (rows.isEmpty) return null;

  final String localId = rows.first['local_id']! as String;
  final Map<String, List<Map<String, Object?>>> verifications = await _groupBy(
    db,
    'verifications',
    <String>[localId],
  );
  final Map<String, List<Map<String, Object?>>> actions = await _groupBy(
    db,
    'actions',
    <String>[localId],
  );

  // 第二轮补漏（批次2）：关联题目以 defect_questions 多对多表为准；
  // 老单没有关联行时回落旧 question_local_id 列（首题兼容），这样详情页
  // 离线/联网都能看到题目，不再依赖云端 GET /defect-tickets/:id/questions。
  final List<DefectLinkedQuestion> linkedQuestions = await _loadLinkedQuestions(
    db,
    rows.first,
  );

  return _ticketFromRow(
    rows.first,
    verifications[localId] ?? const <Map<String, Object?>>[],
    actions[localId] ?? const <Map<String, Object?>>[],
    linkedQuestions,
  );
}

/// 读某张缺陷单的关联题目（本地 defect_questions 表，按 sort ASC）。
///
/// 关联行为空时回落旧 `question_local_id` 列（第二轮 1:1 老数据），
/// 题面从本地 questions 表取；找不到题时不伪造，返回空列表。
Future<List<DefectLinkedQuestion>> _loadLinkedQuestions(
  Database db,
  Map<String, Object?> ticketRow,
) async {
  final String ticketLocalId = ticketRow[Col.localId]! as String;
  final List<LocalDefectQuestion> links = await const DefectQuestionsDao()
      .listByTicket(db, ticketLocalId);

  List<String> questionIds = links
      .map((LocalDefectQuestion l) => l.questionLocalId)
      .toList(growable: false);
  // 关联表为空时回落两类老数据：①defect_tickets.question_local_id（第二轮 1:1）；
  // ②question_id（更早的云端 server_id）。题面优先用缺陷单快照，题目被删也能显示。
  if (questionIds.isEmpty) {
    final Object? legacy = ticketRow['question_local_id'];
    if (legacy is String && legacy.isNotEmpty) questionIds = <String>[legacy];
    if (questionIds.isEmpty) {
      final Object? serverId = ticketRow['question_id'];
      if (serverId is String && serverId.isNotEmpty) {
        questionIds = <String>[serverId];
      }
    }
  }
  if (questionIds.isEmpty) return const <DefectLinkedQuestion>[];

  final QuestionDao qDao = const QuestionDao();
  final List<DefectLinkedQuestion> out = <DefectLinkedQuestion>[];
  for (int i = 0; i < questionIds.length; i++) {
    final LocalQuestion? q = await qDao.getByIdentity(db, questionIds[i]);
    // 题目已删（软删/物理删）时用缺陷单快照兜底——`write_queue` 建单时写入的
    // stem/options/answer/type 冗余列，让级联删题后详情仍能看到当时的题面。
    if (q == null && i == 0) {
      final QuestionSnapshotRow? snap = await LocalDaos.defectTickets
          .readSnapshot(db, ticketLocalId);
      if (snap != null && snap.hasSnapshot && (snap.stem ?? '').isNotEmpty) {
        out.add(
          DefectLinkedQuestion(
            id: snap.questionLocalId ?? ticketLocalId,
            questionId: snap.questionLocalId ?? questionIds[i],
            sort: links.isEmpty ? i : links[i].sort,
            stem: snap.stem ?? '',
            type: snap.questionType ?? '',
            source: 'import',
            difficulty: '',
            createdAt: null,
          ),
        );
        continue;
      }
    }
    if (q == null) continue;
    out.add(
      DefectLinkedQuestion(
        id: links.isEmpty ? q.localId : links[i].localId,
        questionId: q.serverId ?? q.localId,
        sort: links.isEmpty ? i : links[i].sort,
        stem: q.stem,
        type: q.type,
        source: q.isOfficial ? 'official' : 'import',
        difficulty: q.difficulty ?? '',
        createdAt: null,
      ),
    );
  }
  return out;
}

/// 按缺陷单本地 id 取题面快照（读路径批次3：详情展示优先用快照）。
///
/// 快照为空（v4 老单 / 建单时题目已删）返回 null，调用方再回落本地 questions 表。
Future<QuestionSnapshot?> loadTicketQuestionSnapshot(String ticketId) async {
  final Database db = await LocalDb.instance.database;
  // write_queue 用 server_id ?? local_id 作为 ticket.id；这里两个列都认。
  final List<Map<String, Object?>> rows = await db.query(
    'defect_tickets',
    columns: <String>['local_id'],
    where: 'local_id = ? OR server_id = ?',
    whereArgs: <Object?>[ticketId, ticketId],
    limit: 1,
  );
  if (rows.isEmpty) return null;
  final QuestionSnapshotRow? snap = await LocalDaos.defectTickets.readSnapshot(
    db,
    rows.first['local_id']! as String,
  );
  return snapshotFromRow(snap);
}

/// 从本地 questions 表按展示 id（server_id ?? local_id）取一道题。
Future<LocalQuestion?> loadLocalQuestion(String questionId) async {
  final Database db = await LocalDb.instance.database;
  return const QuestionDao().getByIdentity(db, questionId);
}

Future<Map<String, List<Map<String, Object?>>>> _groupBy(
  Database db,
  String table,
  List<String> ticketIds,
) async {
  final String placeholders = List<String>.filled(
    ticketIds.length,
    '?',
  ).join(', ');
  final List<Map<String, Object?>> rows = await db.query(
    table,
    where: '${Col.defectTicketLocalId} IN ($placeholders)',
    whereArgs: ticketIds.cast<Object?>(),
    orderBy: 'created_at ASC, local_id ASC',
  );
  final Map<String, List<Map<String, Object?>>> out =
      <String, List<Map<String, Object?>>>{};
  for (final Map<String, Object?> row in rows) {
    final String key = row[Col.defectTicketLocalId]! as String;
    (out[key] ??= <Map<String, Object?>>[]).add(row);
  }
  return out;
}

/// 本地行 → 页面模型。字段口径与 `defect_api.dart:95 _ticketFromJson` 保持一致
/// （同样的兜底文案、同样只取当前 round 的验证结果），否则同一张单在
/// 「本地渲染」与「刷新后渲染」之间会跳变。
DefectTicket _ticketFromRow(
  Map<String, Object?> row,
  List<Map<String, Object?>> verifications,
  List<Map<String, Object?>> actions,
  List<DefectLinkedQuestion> linkedQuestions,
) {
  final String? nodeId = text(row['knowledge_node_id']);
  final String title =
      text(row['knowledge_node_title']) ??
      (nodeId == null ? '未关联考点' : '考点 ${nodeId.substring(0, 8)}');
  final int round = asInt(row['verification_round'], 1) ?? 1;

  final Map<String, VerifyResult> results = <String, VerifyResult>{};
  for (final Map<String, Object?> v in verifications) {
    if ((asInt(v['round'], 1) ?? 1) != round) continue;
    final String? stage = text(v['stage'])?.toUpperCase();
    if (stage == null) continue;
    results[stage] = VerifyResult.fromWire(text(v['result']) ?? 'pending');
  }

  final DateTime created =
      parseLocalTime(row['created_at'])?.toLocal() ?? DateTime.now();

  return DefectTicket(
    id: (row['server_id'] ?? row['local_id'])! as String,
    qType: text(row['q_type']) ?? '未分类题型',
    errorLayer: text(row['error_layer']) ?? '未归因',
    errorCause: text(row['error_cause']) ?? '尚未填写归因说明',
    // C3：自定义错因（本地列 custom_reason）。
    customReason: text(row['custom_reason']) ?? '',
    priority: DefectPriority.fromWire(text(row['priority'])),
    status: DefectStatus.fromWire(text(row['status']) ?? 'DRAFT'),
    verificationRound: round,
    reopenCount: asInt(row['reopen_count'], 0) ?? 0,
    createdAt: created,
    knowledgeNodeId: nodeId ?? '',
    knowledgeNodeTitle: title,
    subjectName: text(row['subject_name']) ?? '',
    actions: actions
        .map(
          (Map<String, Object?> a) => DefectAction(
            id: (a['server_id'] ?? a['local_id'])! as String,
            content: text(a['content']) ?? '',
            done: (asInt(a['done'], 0) ?? 0) != 0,
            // R4a：动作行的乐观锁版本号是独立的一套，不能用缺陷单的 version。
            version: asInt(a['version'], 1) ?? 1,
          ),
        )
        .toList(growable: false),
    v1: results['V1'] ?? VerifyResult.pending,
    v2: results['V2'] ?? VerifyResult.pending,
    v3: results['V3'] ?? VerifyResult.pending,
    statusHistory: <StatusEvent>[
      StatusEvent(status: DefectStatus.draft, at: created),
      StatusEvent(
        status: DefectStatus.fromWire(text(row['status']) ?? 'DRAFT'),
        at: parseLocalTime(row['updated_at'])?.toLocal() ?? created,
      ),
    ],
    version: asInt(row['version'], 1) ?? 1,
    linkedQuestions: linkedQuestions,
  );
}

/// T4 + T6：待验证任务（V1/V2/V3），urgency 本地复算。
///
/// 进入时间由 `listVerifiableWithEnteredAt` 的 SQL 复现后端 `ENTERED_AT_SQL`：
/// V2/V3 取「上一阶段 pass 的 created_at」，V1 退化用 `updated_at`。
Future<List<VerificationTask>> loadVerificationTasks(
  String userId, {
  String? stage,
  String? urgency,
}) async {
  final Database db = await LocalDb.instance.database;
  final List<Map<String, Object?>> rows = await LocalDaos.defectTickets
      .listVerifiableWithEnteredAt(db, userId);

  final Map<String, String> nodeTitles = await _nodeTitleMap(db);
  final DateTime now = DateTime.now();

  final List<VerificationTask> out = <VerificationTask>[];
  for (final Map<String, Object?> row in rows) {
    final String status = text(row['status']) ?? 'V1';
    if (stage != null && stage.isNotEmpty && stage.toUpperCase() != status)
      continue;

    final int window = windowDaysFor(status);
    // entered_at 由 SQL 的 COALESCE(上一阶段 pass, updated_at) 保证非空；
    // updated_at 在本地是 NOT NULL，所以这里 `!` 是安全的。
    final UrgencyResult computed = computeUrgency(
      row['entered_at']!,
      window,
      now: now,
    );
    if (urgency != null && urgency.isNotEmpty && urgency != computed.urgency)
      continue;

    final String? nodeId = text(row['knowledge_node_id']);
    final String title =
        text(row['knowledge_node_title']) ??
        nodeTitles[nodeId] ??
        (nodeId == null ? '未关联考点' : '考点 ${nodeId.substring(0, 8)}');

    out.add(
      VerificationTask.fromJson(<String, Object?>{
        'id': (row['server_id'] ?? row['local_id'])! as String,
        'stage': status,
        'verification_round': row['verification_round'],
        'reopen_count': row['reopen_count'],
        'knowledge_node_title': title,
        'knowledge_node_freq_tag': row['knowledge_node_freq_tag'],
        'subject_name': row['subject_name'],
        'q_type': row['q_type'],
        ...computed.wire, // urgency / days_left / overdue_days / elapsed_days / window_days / entered_at / due_at
      }),
    );
  }
  return out;
}

/// 考点 id → 标题（列表 SQL 已 JOIN，这里只在个别查询缺列时兜底）。
Future<Map<String, String>> _nodeTitleMap(Database db) async {
  final List<Map<String, Object?>> rows = await db.query(
    'knowledge_nodes',
    columns: <String>['local_id', 'title'],
  );
  final Map<String, String> out = <String, String>{};
  for (final Map<String, Object?> row in rows) {
    final String? id = text(row['local_id']);
    final String? title = text(row['title']);
    if (id != null && title != null) out[id] = title;
  }
  return out;
}

/// 验证看板摘要：**与列表同一份数据源**，避免「列表 3 条、摘要说 4 条」。
///
/// 后端 `verificationSummary` 也是复用 `listVerificationTasks` 再聚合
/// （`server/repositories/defect_tickets.mjs:455`），这里保持同构。
Future<VerificationSummary> loadVerificationSummary(String userId) async {
  final List<VerificationTask> tasks = await loadVerificationTasks(userId);
  int overdue = 0;
  int dueSoon = 0;
  int normal = 0;
  final Map<String, int> byStage = <String, int>{'V1': 0, 'V2': 0, 'V3': 0};
  for (final VerificationTask t in tasks) {
    switch (t.urgency) {
      case Urgency.overdue:
        overdue++;
      case Urgency.dueSoon:
        dueSoon++;
      default:
        normal++;
    }
    byStage[t.stage] = (byStage[t.stage] ?? 0) + 1;
  }
  return VerificationSummary(
    total: tasks.length,
    overdue: overdue,
    dueSoon: dueSoon,
    normal: normal,
    byStage: byStage,
  );
}

/// 缺陷聚合统计：形状与 `GET /users/:id/defect-stats` 完全一致。
///
/// 为什么要照抄云端形状而不是让页面直接用 Map：`home_page` 的
/// `_distributionsFrom` / `_openCount` 已经在读这套键，本地换形状就要改两处
/// 渲染逻辑，还得保证两条路径渲染结果一致（设计 §6.4 R-7 的同类风险）。
Future<Map<String, Object?>> loadDefectStats(String userId) async {
  final Database db = await LocalDb.instance.database;

  final Map<String, int> byLayer = await LocalDaos.defectTickets
      .countOpenByLayer(db, userId);

  final List<Map<String, Object?>> statusRows = await db.rawQuery(
    'SELECT ${Col.status} AS s, COUNT(*) AS n FROM defect_tickets '
    'WHERE ${Col.userId} = ? GROUP BY 1',
    <Object?>[userId],
  );

  // 八态白名单预填 0：与 `server/repositories/defect_tickets.mjs:250` 的
  // `ALL_STATUSES` 一致，缺键会让前端读到 null 而不是 0。
  final Map<String, int> byStatus = <String, int>{
    'DRAFT': 0,
    'ANALYZED': 0,
    'ACTION_DONE': 0,
    'V1': 0,
    'V2': 0,
    'V3': 0,
    'REOPENED': 0,
    'CLOSED': 0,
  };
  for (final Map<String, Object?> row in statusRows) {
    final String? key = text(row['s']);
    final int? n = asInt(row['n'], 0);
    if (key != null && byStatus.containsKey(key) && n != null)
      byStatus[key] = n;
  }

  final int total = byStatus.values.fold<int>(0, (int a, int b) => a + b);
  final int closed = byStatus['CLOSED'] ?? 0;

  return <String, Object?>{
    'by_layer': byLayer.entries
        .map(
          (MapEntry<String, int> e) => <String, Object?>{
            'error_layer': e.key,
            'count': e.value,
          },
        )
        .toList(growable: false),
    'by_status': byStatus,
    'open_total': total - closed,
    'closed_total': closed,
    'total': total,
  };
}

/// 建单页科目选择器（Bug2）：某考试目标下全部科目 + 每门考点数。
///
/// 入口（defects_page / home_page）用 loadFirstSubject 只取第一门科目，
/// 导入兜底「未分类」常排第一且零考点，用户新建科目下的考点永远看不到。
/// 这里一次 JOIN 拿到全部科目与各自考点数，让建单页能选科目并看到
/// 「有考点的那门」。
///
/// 返回形状在 loadPracticeSubjects 基础上多一个 node_count：
/// {id, name, kind, node_count}；id 仍是 wire id（server_id ?? local_id），
/// 与 loadKnowledgeNodes 入参口径一致。
Future<List<Map<String, Object?>>> loadSubjectsWithNodeCounts(
  String examProfileId,
) async {
  final Database db = await LocalDb.instance.database;
  final List<Map<String, Object?>> profileRows = await db.query(
    'exam_profiles',
    columns: <String>['local_id', 'server_id'],
    where: 'server_id = ? OR local_id = ?',
    whereArgs: <Object?>[examProfileId, examProfileId],
    limit: 1,
  );
  final String localProfileId = profileRows.isEmpty
      ? examProfileId
      : (profileRows.first['local_id'] as String? ?? examProfileId);
  // 兼容历史口径：subjects.exam_profile_id 可能存 profile 的 local_id 或
  // server_id（阶段2b-1 级联删除同样按两套 id 处理）。
  final String? serverProfileId = profileRows.isEmpty
      ? null
      : (profileRows.first['server_id'] as String?);
  final List<Object?> args = <Object?>[localProfileId];
  String where = 's.exam_profile_id = ?';
  if (serverProfileId != null && serverProfileId != localProfileId) {
    where += ' OR s.exam_profile_id = ?';
    args.add(serverProfileId);
  }
  final List<Map<String, Object?>> rows = await db.rawQuery(
    'SELECT s.local_id AS lid, s.server_id AS sid, s.name AS name, '
    's.kind AS kind, '
    '(SELECT COUNT(*) FROM knowledge_nodes kn '
    ' WHERE kn.subject_id = s.local_id) AS node_count '
    'FROM subjects s WHERE $where '
    'ORDER BY s.created_at ASC, s.local_id ASC',
    args,
  );
  return rows
      .map(
        (Map<String, Object?> row) => <String, Object?>{
          'id': row['sid'] ?? row['lid'],
          'name': row['name'],
          'kind': row['kind'],
          'node_count': asInt(row['node_count'], 0) ?? 0,
        },
      )
      .toList(growable: false);
}

/// 建单页默认科目选择（纯函数，便于单测）：
/// 入口传入的科目若属于本档案就沿用；否则退到第一门有考点的科目；再否则第一门。
String? pickDefectDefaultSubjectId(
  List<Map<String, Object?>> subjects,
  String passedSubjectId,
) {
  if (subjects.isEmpty) return null;
  final bool passedExists = subjects.any(
    (Map<String, Object?> s) => '${s['id']}' == passedSubjectId,
  );
  if (passedExists) return passedSubjectId;
  for (final Map<String, Object?> s in subjects) {
    if (((s['node_count'] as int?) ?? 0) > 0) return '${s['id']}';
  }
  return '${subjects.first['id']}';
}

/// 阶段3.5：按考试目标统计卡片背面的三项数据（题库 / 已练 / 缺陷单）。
///
/// 关键：questions / attempts / defect_tickets 自身都没有 exam_profile_id，
/// 必须先解析目标 wire id → local id，再经 subjects.exam_profile_id 圈定该目标
/// 关联的科目 local_id 集合；**禁止直接 COUNT 全库 questions**，否则多目标
/// 场景下切卡后三项统计会串用别的目标的数据。
/// 返回 `{question_total, practiced_total, defect_total}`。
Future<Map<String, int>> loadExamProfileStats(
  String examProfileId, {
  required String userId,
}) async {
  final Database db = await LocalDb.instance.database;
  final List<Map<String, Object?>> profileRows = await db.query(
    'exam_profiles',
    columns: <String>['local_id', 'server_id'],
    where: 'server_id = ? OR local_id = ?',
    whereArgs: <Object?>[examProfileId, examProfileId],
    limit: 1,
  );
  final String localProfileId = profileRows.isEmpty
      ? examProfileId
      : (profileRows.first['local_id'] as String? ?? examProfileId);
  final String? serverProfileId = profileRows.isEmpty
      ? null
      : (profileRows.first['server_id'] as String?);

  final List<Object?> subArgs = <Object?>[localProfileId];
  String subWhere = 'exam_profile_id = ?';
  if (serverProfileId != null && serverProfileId != localProfileId) {
    subWhere += ' OR exam_profile_id = ?';
    subArgs.add(serverProfileId);
  }
  final List<Map<String, Object?>> subRows = await db.query(
    'subjects',
    columns: <String>['local_id'],
    where: subWhere,
    whereArgs: subArgs,
  );
  final List<String> subjectIds = subRows
      .map((Map<String, Object?> r) => '${r['local_id']}')
      .toList(growable: false);
  if (subjectIds.isEmpty) {
    return <String, int>{
      'question_total': 0,
      'practiced_total': 0,
      'defect_total': 0,
    };
  }
  final String inClause = List<String>.filled(subjectIds.length, '?').join(',');
  final List<Object?> ids = List<Object?>.from(subjectIds);

  // ① 题库总数：本人私有 + 官方题，未删除，且属于本目标的科目。
  final List<Map<String, Object?>> qRows = await db.rawQuery(
    'SELECT COUNT(*) AS n FROM questions '
    'WHERE deleted_at IS NULL AND subject_id IN ($inClause) '
    'AND (user_id = ? OR is_official = 1)',
    <Object?>[...ids, userId],
  );
  // ② 已练题数：attempts 经 question_id 关联 questions.subject_id（local id 口径），
  //    只数本人作答过的不同题目；同样限定在本目标的科目内。
  final List<Map<String, Object?>> aRows = await db.rawQuery(
    'SELECT COUNT(DISTINCT a.question_id) AS n FROM attempts a '
    'JOIN questions q ON (q.local_id = a.question_id OR q.server_id = a.question_id) '
    'WHERE a.user_id = ? AND q.deleted_at IS NULL AND q.subject_id IN ($inClause)',
    <Object?>[userId, ...ids],
  );
  // ③ 缺陷单数：defect_tickets.exam_profile_id 直连，或经 knowledge_node → subject 兜底。
  final String extraProfile = serverProfileId != null
      ? 'OR d.exam_profile_id = ? '
      : '';
  final List<Map<String, Object?>> dRows = await db.rawQuery(
    'SELECT COUNT(*) AS n FROM defect_tickets d '
    'LEFT JOIN knowledge_nodes kn ON kn.local_id = d.knowledge_node_id '
    'WHERE d.user_id = ? AND (d.exam_profile_id = ? $extraProfile'
    'OR kn.subject_id IN ($inClause))',
    <Object?>[
      userId,
      localProfileId,
      if (serverProfileId != null) serverProfileId,
      ...ids,
    ],
  );
  return <String, int>{
    'question_total': (qRows.first['n'] as int?) ?? 0,
    'practiced_total': (aRows.first['n'] as int?) ?? 0,
    'defect_total': (dRows.first['n'] as int?) ?? 0,
  };
}
