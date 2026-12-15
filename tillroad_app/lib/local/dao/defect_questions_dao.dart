// 缺陷单 ↔ 题目 多对多关联表的 DAO（本地 schema v6，第二轮补漏）。
//
// 为什么单独建表：第二轮本地化时缺陷单只靠 `defect_tickets.question_local_id`
// 单字段与题目做 1:1 关联，而云端 `defect_questions` 是一对多（可关联多题并排序）。
// 补漏后本地也支持多题：关联行落这张表，`question_local_id` 保留为兼容旧数据的
// 「首题」冗余列，读取时以本表为准、空表时回落旧列。
//
// DAO 只做 CRUD（见 dao_base.dart 的职责边界）：不校验、不级联、不推送。
// 级联（删题/删单）由 `lib/local/defect_cascade.dart` 显式调用本 DAO 完成。

import 'dart:math';

import 'package:sqflite/sqflite.dart';

import '../../logging/app_logger.dart';
import 'dao_base.dart';

/// 生成一个 v4 形状的本地主键（与 `write_queue.dart` 的 `newLocalId()` 同算法）。
///
/// 刻意不在 DAO 层 import `write_queue.dart`：那会把 DAO 反向依赖到写队列/AppLogger
/// 一整条链上。这里只需一个不碰撞的随机串，16 行自洽实现即可。
String _newLocalId() {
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

/// `defect_questions` 本地关联行。
class LocalDefectQuestion {
  const LocalDefectQuestion({
    required this.localId,
    required this.defectTicketLocalId,
    required this.questionLocalId,
    required this.sort,
    this.createdAt,
    this.updatedAt,
    this.version = 1,
  });

  final String localId;
  final String defectTicketLocalId;
  final String questionLocalId;
  final int sort;
  final String? createdAt;
  final String? updatedAt;
  final int version;

  Map<String, Object?> toRow() => <String, Object?>{
        Col.localId: localId,
        'defect_ticket_local_id': defectTicketLocalId,
        'question_local_id': questionLocalId,
        'sort': sort,
        Col.createdAt: createdAt,
        Col.updatedAt: updatedAt,
        Col.version: version,
      };

  factory LocalDefectQuestion.fromRow(Map<String, Object?> row) {
    return LocalDefectQuestion(
      localId: row[Col.localId]! as String,
      defectTicketLocalId: row['defect_ticket_local_id']! as String,
      questionLocalId: row['question_local_id']! as String,
      sort: (row['sort'] as int?) ?? 0,
      createdAt: row[Col.createdAt] as String?,
      updatedAt: row[Col.updatedAt] as String?,
      version: (row[Col.version] as int?) ?? 1,
    );
  }
}

/// 缺陷单 ↔ 题目 关联表 DAO。
///
/// 所有方法都接收 [DatabaseExecutor]，页面直接调用传 `Database`，
/// 批量写包进 `db.transaction(...)` 时传 `Transaction`。
class DefectQuestionsDao {
  const DefectQuestionsDao();

  static const String table = 'defect_questions';

  /// 关联一道题，返回插入行数（1 成功 / 0 重复被忽略）。
  ///
  /// 同一 (ticket, question) 只能有一条（唯一索引 `ux_dq_ticket_question`），
  /// 用 `INSERT OR IGNORE` 让重复关联静默跳过而不抛异常。
  Future<int> insert(
    DatabaseExecutor db,
    String ticketLocalId,
    String questionLocalId,
    int sort,
  ) async {
    final String now = nowIso();
    final int rowId = await db.insert(
      table,
      <String, Object?>{
        Col.localId: _newLocalId(),
        'defect_ticket_local_id': ticketLocalId,
        'question_local_id': questionLocalId,
        'sort': sort,
        Col.createdAt: now,
        Col.updatedAt: now,
        Col.version: 1,
      },
      conflictAlgorithm: ConflictAlgorithm.ignore,
    );
    // sqflite 成功时返回 rowid、被 IGNORE 时返回 0；归一成 1/0 便于调用方计数。
    final int rows = rowId > 0 ? 1 : 0;
    AppLogger.instance.info(
      'LOCAL',
      'defect_questions insert: ticket=$ticketLocalId question=$questionLocalId result=$rows',
    );
    return rows;
  }

  /// 取消一道题的关联，返回删除行数（0 表示本来就没关联）。
  Future<int> deleteByTicketAndQuestion(
    DatabaseExecutor db,
    String ticketLocalId,
    String questionLocalId,
  ) async {
    return db.delete(
      table,
      where: 'defect_ticket_local_id = ? AND question_local_id = ?',
      whereArgs: <Object?>[ticketLocalId, questionLocalId],
    );
  }

  /// 按 sort ASC 取某缺陷单关联的全部行。
  Future<List<LocalDefectQuestion>> listByTicket(
    DatabaseExecutor db,
    String ticketLocalId,
  ) async {
    final List<Map<String, Object?>> rows = await db.query(
      table,
      where: 'defect_ticket_local_id = ?',
      whereArgs: <Object?>[ticketLocalId],
      orderBy: 'sort ASC, local_id ASC',
    );
    return rows.map(LocalDefectQuestion.fromRow).toList(growable: false);
  }

  /// 仅取题目 id 列表（详情页渲染关联题目时的轻量查询）。
  Future<List<String>> listQuestionIdsByTicket(
    DatabaseExecutor db,
    String ticketLocalId,
  ) async {
    final List<Map<String, Object?>> rows = await db.query(
      table,
      columns: <String>['question_local_id'],
      where: 'defect_ticket_local_id = ?',
      whereArgs: <Object?>[ticketLocalId],
      orderBy: 'sort ASC, local_id ASC',
    );
    return rows
        .map((Map<String, Object?> r) => r['question_local_id']! as String)
        .toList(growable: false);
  }

  /// 重排：按 [orderedQuestionLocalIds] 的目标顺序重写 sort。
  ///
  /// 先删旧行再按新顺序插入，保证 sort 连续。不在列表里的关联题会被删除
  /// （语义与云端 `PUT /questions/sort` 一致：ids 就是目标全集）。
  /// 调用方应包进 `db.transaction(...)` 以保证原子性。返回最终写入行数。
  Future<int> reorder(
    DatabaseExecutor db,
    String ticketLocalId,
    List<String> orderedQuestionLocalIds,
  ) async {
    await db.delete(
      table,
      where: 'defect_ticket_local_id = ?',
      whereArgs: <Object?>[ticketLocalId],
    );
    int written = 0;
    for (int i = 0; i < orderedQuestionLocalIds.length; i++) {
      written += await insert(db, ticketLocalId, orderedQuestionLocalIds[i], i);
    }
    return written;
  }

  /// 删除某缺陷单的全部关联行（删单时由级联调用），返回删除行数。
  Future<int> deleteByTicket(
    DatabaseExecutor db,
    String ticketLocalId,
  ) async {
    return db.delete(
      table,
      where: 'defect_ticket_local_id = ?',
      whereArgs: <Object?>[ticketLocalId],
    );
  }

  /// 反查某道题关联的全部缺陷单 local_id（删题级联用）。
  Future<List<String>> listByQuestion(
    DatabaseExecutor db,
    String questionLocalId,
  ) async {
    final List<Map<String, Object?>> rows = await db.query(
      table,
      columns: <String>['defect_ticket_local_id'],
      where: 'question_local_id = ?',
      whereArgs: <Object?>[questionLocalId],
    );
    return rows
        .map((Map<String, Object?> r) => r['defect_ticket_local_id']! as String)
        .toList(growable: false);
  }

  /// 删除某道题在全部缺陷单里的关联行（删题级联用），返回删除行数。
  Future<int> deleteByQuestion(
    DatabaseExecutor db,
    String questionLocalId,
  ) async {
    return db.delete(
      table,
      where: 'question_local_id = ?',
      whereArgs: <Object?>[questionLocalId],
    );
  }
}
