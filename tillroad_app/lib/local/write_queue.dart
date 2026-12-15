// 缺陷单五操作的本地写入口（第二轮本地化后：纯本地 DAO，不再入队/推送）。
//
// 历史（R4a）：写本地 + 入 pending_operations + push_engine 补推。
// 现状（第二轮缺陷单本地化）：云端缺陷单端点全部废弃，五个操作只在本地 SQLite
// 落库，sync_state 恒 synced，不再产生任何待推送操作。保留类名与 WriteQueueResult
// 结构，是为了四个页面的调用方零改动；opId 恒 0（无队列行）。
//
// 状态机校验前置仍是硬约束：非法操作（DRAFT 直接提交 V1、归因写禁用语）
// 在本地就抛 LocalValidationException，根本不落库。

import 'dart:math';

import 'package:sqflite/sqflite.dart';

import '../logging/app_logger.dart';
import 'dao/dao_base.dart';
import 'dao/defect_questions_dao.dart' show DefectQuestionsDao;
import 'dao/table_daos.dart';
import 'local_db.dart';
import 'local_state_machine.dart';
import 'question_snapshot.dart';

/// 生成一个 v4 UUID（本地主键用）。
///
/// 为什么不引 `uuid` 包：R4a 硬约束「不引新依赖」，而这里只需要一个不会碰撞的
/// 随机串 —— 用 `Random.secure()` 取 16 字节，按 RFC 4122 打上版本位即可。
/// 注意：它**不是**密码学用途，也刻意不用 `dart:math` 的伪随机（那样同一毫秒
/// 创建的两条会在不同进程里撞车）。
String newLocalId() {
  final Random rng = Random.secure();
  final List<int> bytes = List<int>.generate(16, (_) => rng.nextInt(256));
  bytes[6] = (bytes[6] & 0x0f) | 0x40; // version 4
  bytes[8] = (bytes[8] & 0x3f) | 0x80; // variant 10
  String hex(int start, int end) => bytes
      .sublist(start, end)
      .map((int b) => b.toRadixString(16).padLeft(2, '0'))
      .join();
  return '${hex(0, 4)}-${hex(4, 6)}-${hex(6, 8)}-${hex(8, 10)}-${hex(10, 16)}';
}

/// 入队结果。
class WriteQueueResult {
  const WriteQueueResult({
    required this.ticketLocalId,
    required this.opId,
    required this.status,
  });

  /// 缺陷单的本地主键（页面后续操作都用它定位，不再依赖 server_id）。
  final String ticketLocalId;

  /// 队列行自增 id（调试与日志用）。
  final int opId;

  /// 乐观更新后的单状态（`DRAFT`/`ANALYZED`/`V1`/`V2`/`V3`/`REOPENED`/`CLOSED`）。
  final String status;

  @override
  String toString() => 'WriteQueueResult($ticketLocalId, op#$opId, $status)';
}

/// 五个写操作的入队入口。
///
/// 每个方法都是「一个事务内完成：校验 → 写本地实体 → 写队列」，任一步失败整体回滚，
/// 不会出现「本地改了但队列没记」的半成品状态。
abstract final class WriteQueue {
  WriteQueue._();

  /// 建单（任务 B2 的第一条路径）。
  ///
  /// 校验策略（与后端 `create` 一致）：
  ///   · 带了 `errorLayer` → 视为「建单即归因」，走完整 `assertAnalyzable`；
  ///   · 没带 → 建 DRAFT 存草稿，只挡禁用语（否则后续 analyze 一定失败）。
  static Future<WriteQueueResult> enqueueCreateDefect({
    required String userId,
    required String examProfileId,
    required String qType,
    required String errorCause,
    String? errorLayer,
    String? customReason,
    String? knowledgeNodeId,
    String? priority,
    String? questionId,
    String? questionLocalId,
    List<String> actions = const <String>[],
  }) async {
    final String? layer = errorLayer?.trim();
    final String cause = errorCause.trim();
    final bool analyzable = layer != null && layer.isNotEmpty;
    if (analyzable) {
      assertAnalyzable(status: 'DRAFT', errorLayer: layer, errorCause: cause);
    } else if (cause.isNotEmpty) {
      assertNoForbiddenPhrase(cause);
    }

    final List<String> cleanedActions = actions
        .map((String a) => a.trim())
        .where((String a) => a.isNotEmpty)
        .toList(growable: false);

    final Database db = await LocalDb.instance.database;
    final String ticketLocalId = newLocalId();
    final String now = nowIso();
    final String status = analyzable ? 'ANALYZED' : 'DRAFT';

    return db.transaction<WriteQueueResult>((Transaction txn) async {
      await _ticketDao.insert(txn, <String, Object?>{
        Col.localId: ticketLocalId,
        Col.serverId: null,
        Col.syncState: SyncState.synced,
        Col.userId: userId,
        'exam_profile_id': examProfileId,
        'knowledge_node_id': (knowledgeNodeId?.trim().isEmpty ?? true)
            ? null
            : knowledgeNodeId!.trim(),
        'question_id': (questionId?.trim().isEmpty ?? true)
            ? null
            : questionId!.trim(),
        'q_type': qType,
        'error_layer': analyzable ? layer : null,
        'error_cause': cause.isEmpty ? null : cause,
        // C3 自定义错因：与云端 defect_tickets.custom_reason 一一对应。
        'custom_reason': (customReason?.trim().isEmpty ?? true)
            ? null
            : customReason!.trim(),
        'priority': (priority?.trim().isEmpty ?? true) ? null : priority,
        'status': status,
        Col.verificationRound: 1,
        'reopen_count': 0,
        'reopen_reason': null,
        'closed_at': null,
        Col.createdAt: now,
        Col.updatedAt: now,
        Col.version: 1,
      });

      // 第二轮 Q2：建单时解析关联题并写入题面快照。
      // 注意：question_local_id 只在「本地确实有这道题」时写；questionId 指向不存在的题
      // 时保持 null（旧列 question_id 仍保留原始 id，详情页另有 server_id 回落分支）。
      // 页面可能传云端 server_id（练习结果页用 serverId ?? localId），
      // 这里统一解析成本地 questions.local_id 再写新列。
      String? resolvedQuestionLocalId = questionLocalId?.trim();
      if ((resolvedQuestionLocalId == null || resolvedQuestionLocalId.isEmpty) &&
          questionId != null && questionId.trim().isNotEmpty) {
        final List<Map<String, Object?>> qRows = await txn.query(
          'questions',
          columns: <String>['local_id'],
          where: 'local_id = ? OR server_id = ?',
          whereArgs: <Object?>[questionId.trim(), questionId.trim()],
          limit: 1,
        );
        if (qRows.isNotEmpty) resolvedQuestionLocalId = qRows.first['local_id'] as String;
      }
      if (resolvedQuestionLocalId != null && resolvedQuestionLocalId.isNotEmpty) {
        final QuestionSnapshot? snapshot =
            await buildQuestionSnapshot(txn, resolvedQuestionLocalId);
        if (snapshot != null) {
          await writeQuestionSnapshot(txn, ticketLocalId, snapshot);
        } else {
          await const DefectTicketsDao().writeSnapshots(
            txn,
            ticketLocalId,
            questionLocalId: resolvedQuestionLocalId,
            stemSnapshot: '',
            optionsSnapshot: '[]',
            answerSnapshot: '',
            questionTypeSnapshot: '',
          );
        }

        // 批次2：多对多关联表同步写一行，让详情页 listByTicket 能直接读到。
        await const DefectQuestionsDao()
            .insert(txn, ticketLocalId, resolvedQuestionLocalId, 0);
      }

      // 第二轮：处理动作随建单一并落到本地 actions 表。
      final List<Map<String, Object?>> actionRows = <Map<String, Object?>>[];
      for (final String content in cleanedActions) {
        actionRows.add(<String, Object?>{
          Col.localId: newLocalId(),
          Col.serverId: null,
          Col.syncState: SyncState.synced,
          Col.defectTicketLocalId: ticketLocalId,
          'content': content,
          'done': 0,
          'due': null,
          Col.createdAt: now,
          Col.updatedAt: now,
          Col.version: 1,
        });
      }

      if (actionRows.isNotEmpty) {
        await _actionDao.insertAll(txn, actionRows);
      }

      AppLogger.instance.info('LOCAL', 'createDefect -> $status local=$ticketLocalId (local only, no cloud call)');
      return WriteQueueResult(
        ticketLocalId: ticketLocalId,
        opId: 0,
        status: status,
      );
    });
  }

  /// 归因（DRAFT 补齐 → ANALYZED；REOPENED 重新归因 → ANALYZED 且 round+1）。
  static Future<WriteQueueResult> enqueueAnalyze({
    required String ticketId,
    required String errorLayer,
    required String errorCause,
    required int baseVersion,
    String? customReason,
  }) async {
    final Database db = await LocalDb.instance.database;

    return db.transaction<WriteQueueResult>((Transaction txn) async {
      final Map<String, Object?> row = await _requireTicket(txn, ticketId);
      final String localId = row[Col.localId]! as String;
      final String status = row['status']! as String;
      final int round = _intOf(row['verification_round']) ?? 1;

      // 状态机先行：DRAFT→ANALYZED 合法，REOPENED→ANALYZED 合法，其余（CLOSED 等）拒绝。
      assertAnalyzable(status: status, errorLayer: errorLayer, errorCause: errorCause);

      final bool reopened = status == 'REOPENED';
      final Map<String, Object?> patch = <String, Object?>{
        'error_layer': errorLayer,
        'error_cause': errorCause,
        // C3：自定义错因同步进本地行，并随 payload 上行。
        if (customReason != null && customReason.trim().isNotEmpty)
          'custom_reason': customReason.trim(),
        'status': 'ANALYZED',
        Col.syncState: SyncState.synced,
        Col.updatedAt: nowIso(),
        if (reopened) Col.verificationRound: round + 1,
      };
      await _ticketDao.update(txn, localId, patch);
      AppLogger.instance.info('LOCAL', 'analyze -> ANALYZED local=$localId reopened=$reopened (local only)');
      return WriteQueueResult(ticketLocalId: localId, opId: 0, status: 'ANALYZED');
    });
  }

  /// 标记动作完成（actionId 可以是本地 id，也可以是云端 id —— 内部会解析）。
  ///
  /// R4a 重要修正：这里**不再接收 ticket 的 baseVersion**。
  /// 后端 `PATCH /defect-tickets/:id/actions/:actionId` 的乐观锁作用在
  /// **actions 行自己的 version** 上（`server/repositories/actions.mjs`
  /// 的 `markDone` → `updateWithVersion({table:'actions', ...})`），
  /// 跟缺陷单的 version 是两套。之前客户端传 ticket.version，
  /// 只是因为两者碰巧相等才没炸；一张单两条动作、只标记其中一条时就会错位。
  /// 所以 base_version 一律从本地 action 行读，不再由调用方传。
  static Future<WriteQueueResult> enqueueMarkAction({
    required String ticketId,
    required String actionId,
    required bool done,
  }) async {
    final Database db = await LocalDb.instance.database;

    return db.transaction<WriteQueueResult>((Transaction txn) async {
      final Map<String, Object?> row = await _requireTicket(txn, ticketId);
      final String localId = row[Col.localId]! as String;

      final Map<String, Object?>? action =
          await _resolveAction(txn, localId, actionId);
      if (action == null) {
        throw LocalValidationException(
          'ACTION_NOT_FOUND',
          '找不到这条处理动作，请刷新后重试。',
          details: <String, Object?>{'actionId': actionId},
        );
      }
      final String actionLocalId = action[Col.localId]! as String;
      // 动作行自己的乐观锁版本号（R4a：不能用 ticket.version）；本地化后不再入队。

      await _actionDao.update(txn, actionLocalId, <String, Object?>{
        'done': done ? 1 : 0,
        Col.syncState: SyncState.synced,
        Col.updatedAt: nowIso(),
      });

      // 单本身的 updated_at 变了（详情页据此判断「刚操作过」），但版本不变：
      // 云端 `actions.markDone` 只写 actions 表，缺陷单 version 不动。
      await _ticketDao.update(txn, localId, <String, Object?>{
        Col.updatedAt: nowIso(),
      });

      // 批次 1（问题 2 状态死锁）：ANALYZED → ACTION_DONE 原来只在云端
      // beginVerification 里做（后端同事务两跳），本地化后没有任何写路径写
      // ACTION_DONE，导致 ANALYZED 永远进不了 V1。这里在标记动作完成的
      // 同一事务里检查该单动作是否全部完成，全 done 且仍为 ANALYZED 时推进。
      String nextStatus = row['status']! as String;
      if (nextStatus == 'ANALYZED') {
        final List<Map<String, Object?>> rowsAfter =
            await _actionDao.listByTicket(txn, localId);
        final List<Map<String, Object?>> active = rowsAfter
            .where((Map<String, Object?> a) =>
                ((a['content'] as String?) ?? '').trim().isNotEmpty)
            .toList(growable: false);
        final bool allDone = active.isNotEmpty &&
            active.every((Map<String, Object?> a) => (a['done'] as int?) == 1);
        if (allDone) {
          await _ticketDao.update(txn, localId, <String, Object?>{
            'status': 'ACTION_DONE',
            Col.updatedAt: nowIso(),
          });
          nextStatus = 'ACTION_DONE';
          AppLogger.instance.info(
            'LOCAL',
            'markAction done, ticket status -> ACTION_DONE',
          );
        }
      }

      AppLogger.instance.info('LOCAL', 'markAction on local=$localId (local only)');
      return WriteQueueResult(
        ticketLocalId: localId,
        opId: 0,
        status: nextStatus,
      );
    });
  }

  /// 进入验证（ACTION_DONE → V1，云端一步两跳，本地只乐观前进到 V1）。
  static Future<WriteQueueResult> enqueueBeginVerification({
    required String ticketId,
    required int baseVersion,
  }) async {
    final Database db = await LocalDb.instance.database;

    return db.transaction<WriteQueueResult>((Transaction txn) async {
      final Map<String, Object?> row = await _requireTicket(txn, ticketId);
      final String localId = row[Col.localId]! as String;
      final String status = row['status']! as String;

      // 门禁：至少一条动作且全部完成（与后端 actions.assertAllDone 同口径）。
      final List<Map<String, Object?>> actionRows =
          await _actionDao.listByTicket(txn, localId);
      assertCanBeginVerification(
        actionRows
            .map((Map<String, Object?> a) => LocalActionState(
                  content: (a['content'] as String?) ?? '',
                  done: (a['done'] as int?) == 1,
                ))
            .toList(growable: false),
      );
      assertBeginVerification(status);

      await _ticketDao.update(txn, localId, <String, Object?>{
        'status': 'V1',
        Col.syncState: SyncState.synced,
        Col.updatedAt: nowIso(),
      });
      // (beginVerification enqueue block removed — pure local write)
      AppLogger.instance.info('LOCAL', 'beginVerification -> V1 local=$localId (local only)');
      return WriteQueueResult(ticketLocalId: localId, opId: 0, status: 'V1');
    });
  }


  /// 提交验证（pass → 下一阶段 / V3 pass → CLOSED；fail → REOPENED 且 reopen_count+1）。
  static Future<WriteQueueResult> enqueueSubmitVerification({
    required String ticketId,
    required String stage,
    required String verifyType,
    required String result,
    required int baseVersion,
    String? questionId,
    String? evidence,
  }) async {
    final Database db = await LocalDb.instance.database;

    return db.transaction<WriteQueueResult>((Transaction txn) async {
      final Map<String, Object?> row = await _requireTicket(txn, ticketId);
      final String localId = row[Col.localId]! as String;
      final String status = row['status']! as String;
      final int round = _intOf(row[Col.verificationRound]) ?? 1;
      final int reopenCount = _intOf(row['reopen_count']) ?? 0;

      validateVerifyType(stage: stage, verifyType: verifyType);
      final VerificationDecision decision = applyVerification(
        LocalTicketState(
          status: status,
          reopenCount: reopenCount,
          verificationRound: round,
        ),
        stage,
        result,
      );

      // 同单同阶段同轮次只能有一条（本地唯一索引会拦，先给出可读错误）。
      final Map<String, Object?>? dup =
          await _verificationDao.findByStageRound(txn, localId, stage, round);
      if (dup != null) {
        throw LocalValidationException(
          'DUPLICATE_VERIFICATION',
          '第 $round 轮的 $stage 验证已提交过，不能重复提交。',
          details: <String, Object?>{'stage': stage, 'round': round},
        );
      }

      final String now = nowIso();
      await _ticketDao.update(txn, localId, <String, Object?>{
        'status': decision.status,
        'reopen_count': decision.reopenCount,
        Col.syncState: SyncState.synced,
        Col.updatedAt: now,
        if (decision.status == 'CLOSED') 'closed_at': now,
      });
      await _verificationDao.insert(txn, <String, Object?>{
        Col.localId: newLocalId(),
        Col.serverId: null,
        Col.syncState: SyncState.synced,
        Col.defectTicketLocalId: localId,
        Col.stage: stage,
        Col.round: round,
        'verify_type': verifyType,
        'question_id': (questionId?.trim().isEmpty ?? true) ? null : questionId!.trim(),
        'result': result,
        'evidence': (evidence?.trim().isEmpty ?? true) ? null : evidence!.trim(),
        'verified_at': now,
        Col.createdAt: now,
        Col.version: 1,
      });


      // (submitVerification enqueue block removed — pure local write)
      AppLogger.instance.info('LOCAL', 'submitVerification -> ${decision.status} local=$localId (local only)');
      return WriteQueueResult(
        ticketLocalId: localId,
        opId: 0,
        status: decision.status,
      );
    });
  }


  // ─────────────────────────── 内部工具 ───────────────────────────

  static const DefectTicketsDao _ticketDao = LocalDaos.defectTickets;
  static const ActionsDao _actionDao = LocalDaos.actions;
  static const VerificationsDao _verificationDao = LocalDaos.verifications;

  /// 页面传进来的 id 可能是 `server_id`（已同步的单）或 `local_id`（离线新建的单）。
  static Future<Map<String, Object?>> _requireTicket(
    DatabaseExecutor db,
    String ticketId,
  ) async {
    final Map<String, Object?>? byLocal = await _ticketDao.getByLocalId(db, ticketId);
    if (byLocal != null) return byLocal;
    final Map<String, Object?>? byServer = await _ticketDao.getByServerId(db, ticketId);
    if (byServer != null) return byServer;
    throw LocalValidationException(
      'TICKET_NOT_FOUND',
      '本地找不到这张缺陷单，请下拉刷新后重试。',
      details: <String, Object?>{'ticketId': ticketId},
    );
  }

  static Future<Map<String, Object?>?> _resolveAction(
    DatabaseExecutor db,
    String ticketLocalId,
    String actionId,
  ) async {
    final List<Map<String, Object?>> actions =
        await _actionDao.listByTicket(db, ticketLocalId);
    for (final Map<String, Object?> a in actions) {
      if (a[Col.localId] == actionId || a[Col.serverId] == actionId) return a;
    }
    return null;
  }

  // _enqueue 已移除（第二轮：缺陷单写操作不再入队）。

  static int? _intOf(Object? value) {
    if (value is int) return value;
    if (value is num) return value.toInt();
    if (value is String) return int.tryParse(value);
    return null;
  }
}

/// 页面用的辅助查询：缺陷单现在纯本地写，`sync_state` 恒 synced，
/// 保留这些接口只为兼容既有页面调用（永远返回空/0）。
abstract final class WriteQueueStatus {
  WriteQueueStatus._();

  static Future<Map<String, int>> ticketSyncStates() async => <String, int>{};
  static Future<Set<String>> ticketIdsInConflict() async => <String>{};
  static Future<int> pendingOpCount(String ticketId) async => 0;
  static Future<int> clearConflicts(String ticketId) async => 0;
}

