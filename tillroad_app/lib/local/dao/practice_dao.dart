// v7 练习本地表 `practice_sessions` / `attempts` 的 DAO（阶段2a）。
//
// 为什么单独一个文件而不是并进 table_daos.dart：
//   那两张表不是「云端投影的同步表」——attempts 的 session_id 是本地归组列，
//   且阶段2a 只做本地奠基，不接同步（阶段3 才删云依赖）。放进 LocalDaos.all
//   会让 R3 对账把它们当同步表遍历。故按 questions 的先例：独立 DAO + 独立
//   静态常量，不进 all。
//
// 公共 CRUD 全部继承 SyncTableDao，子类只补「按用户 / 按会话」过滤。

import 'dart:convert' show jsonEncode;

import 'package:sqflite/sqflite.dart';

import 'dao_base.dart';
import 'sync_table_dao.dart';

/// 一次练习的归组行（字段形状见 local_schema.dart 的 kLocalPracticeSchemaStatements）。
class PracticeSessionsDao extends SyncTableDao {
  const PracticeSessionsDao()
    : super(table: 'practice_sessions', primaryKey: Col.localId);

  /// 某用户的练习会话，新的在前（对齐云端 list /practice-sessions 的排序）。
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
        orderBy: 'created_at DESC, local_id DESC',
        limit: limit,
        offset: offset,
      ),
    );
  }
}

/// 一次练习里每题的作答行。
class AttemptsDao extends SyncTableDao {
  const AttemptsDao() : super(table: 'attempts', primaryKey: Col.localId);

  /// 某用户的逐题作答，新的在前。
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
        orderBy: 'created_at DESC, local_id DESC',
        limit: limit,
        offset: offset,
      ),
    );
  }

  /// 按本地 id + 用户取一条会话（详情入口；非该用户的会话视为不存在）。
  Future<Map<String, Object?>?> getByIdentity(
    DatabaseExecutor db,
    String localId,
    String userId,
  ) async {
    final List<Map<String, Object?>> rows = await list(
      db,
      query: LocalQuery(
        where: <String, Object?>{Col.localId: localId, Col.userId: userId},
        limit: 1,
      ),
    );
    return rows.isEmpty ? null : rows.first;
  }

  /// 某次会话的逐题作答，按创建顺序（练习报告页要按答题顺序回放）。
  Future<List<Map<String, Object?>>> listBySession(
    DatabaseExecutor db,
    String sessionId,
  ) {
    return list(
      db,
      query: LocalQuery(
        where: <String, Object?>{'session_id': sessionId},
        orderBy: 'created_at ASC, local_id ASC',
      ),
    );
  }

  /// 删除某会话的全部作答（本地重做该会话时用）。
  Future<int> deleteBySession(DatabaseExecutor db, String sessionId) => db
      .delete(table, where: 'session_id = ?', whereArgs: <Object?>[sessionId]);

  /// 按 session_id + question_id（+ 答案文本）反查 attempt.local_id。
  ///
  /// 改判入口手里只有 question_id / user_answer，写 grade_meta 前必须先拿到
  /// attempts.local_id；答案文本可空，空答案用 IS NULL 精确匹配。
  Future<String?> findAttemptLocalId(
    DatabaseExecutor db,
    String sessionId,
    String questionId, {
    String? answerText,
  }) async {
    final List<Map<String, Object?>> rows = await db.query(
      table,
      columns: const <String>[Col.localId],
      where: answerText == null
          ? 'session_id = ? AND question_id = ? AND answer_text IS NULL'
          : 'session_id = ? AND question_id = ? AND answer_text = ?',
      whereArgs: answerText == null
          ? <Object?>[sessionId, questionId]
          : <Object?>[sessionId, questionId, answerText],
      orderBy: 'created_at ASC, local_id ASC',
      limit: 1,
    );
    return rows.isEmpty ? null : rows.first[Col.localId] as String?;
  }

  /// 人工改判：写回整题 is_correct 与 grade_meta 快照。
  ///
  /// 只更新这两个字段和 updated_at，不动 sync_state / version —— 历史判定
  /// 直接以快照为准，后续同步按既有队列口径处理。
  Future<int> updateVerdict(
    DatabaseExecutor db,
    String attemptLocalId, {
    required bool? isCorrect,
    required Map<String, Object?> gradeMeta,
  }) => db.update(
    table,
    <String, Object?>{
      'is_correct': isCorrect == null ? null : (isCorrect ? 1 : 0),
      'grade_meta': jsonEncode(gradeMeta),
      Col.updatedAt: nowIso(),
    },
    where: '${Col.localId} = ?',
    whereArgs: <Object?>[attemptLocalId],
  );
}
