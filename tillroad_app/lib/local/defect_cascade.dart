// 删题级联 deleting a local question → deleting its linked local defect tickets.
//
// 第二轮缺陷单本地化·批次3 Q3：缺陷单与本地题 1:1（`question_local_id`）。
// 删除本地题时，必须先告诉用户「该题关联 N 个缺陷单，删除后将同步删除这些缺陷单」，
// 拿到确认后才物理删除缺陷单及其 actions / verifications 子表。
//
// 为什么独立成文件：级联跨三张表 + 需要事务，放页面里会变成一大坨难以测试的
// 过程代码。这里的 [countLinkedTickets] / [deleteQuestionsWithTickets] 只依赖
// DatabaseExecutor，可以在宿主 SQLite（sqflite_common_ffi）里直接单测。

import 'package:sqflite/sqflite.dart';

import 'dao/dao_base.dart' show Col;
import 'dao/table_daos.dart' show LocalDaos;

/// 统计 [questionLocalIds] 中每道题关联的缺陷单数量（未删题前调用）。
///
/// 用一次 `IN (...)` 查询避免逐题往返；返回的 map 只包含「有关联」的题，
/// 没命中的题不写入，调用方用 `map[localId] ?? 0` 即可。
Future<Map<String, int>> countLinkedTickets(
  DatabaseExecutor db,
  Iterable<String> questionLocalIds,
) async {
  final List<String> ids = questionLocalIds.toList();
  if (ids.isEmpty) return <String, int>{};
  final String placeholders = List<String>.filled(ids.length, '?').join(', ');
  final List<Map<String, Object?>> rows = await db.rawQuery(
    'SELECT question_local_id, COUNT(*) AS n FROM defect_tickets '
    'WHERE question_local_id IN ($placeholders) '
    'GROUP BY question_local_id',
    ids,
  );
  final Map<String, int> out = <String, int>{};
  for (final Map<String, Object?> row in rows) {
    final Object? id = row['question_local_id'];
    final Object? n = row['n'];
    if (id is String && n is int) out[id] = n;
  }
  return out;
}

/// 删除题 + 级联删除其关联缺陷单（含 actions / verifications 子表）。
///
/// 顺序（全部在 [db] 事务里由调用方包好）：
///   1. 反查 `question_local_id IN (...)` 的缺陷单 local_id；
///   2. 逐单删 actions、verifications，再删 defect_tickets（物理删）；
///   3. 软删 questions（`QuestionDao.archive` 由调用方传入的 [archiveQuestion] 完成，
///      这样 cascade 模块不依赖具体 DAO，也方便测试时替换成任意函数）。
///
/// 返回被级联删除的缺陷单数量。
Future<int> deleteQuestionsWithTickets(
  DatabaseExecutor db,
  Iterable<String> questionLocalIds, {
  required Future<void> Function(String localId) archiveQuestion,
}) async {
  final List<String> ids = questionLocalIds.toList();
  if (ids.isEmpty) return 0;
  final String placeholders = List<String>.filled(ids.length, '?').join(', ');
  final List<Map<String, Object?>> ticketRows = await db.rawQuery(
    'SELECT ${Col.localId} FROM defect_tickets '
    'WHERE question_local_id IN ($placeholders)',
    ids,
  );
  final List<String> ticketIds = <String>[
    for (final Map<String, Object?> row in ticketRows)
      row[Col.localId] as String,
  ];
  for (final String ticketId in ticketIds) {
    await LocalDaos.actions.deleteByTicketLocalId(db, ticketId);
    await LocalDaos.verifications.deleteByTicketLocalId(db, ticketId);
    await LocalDaos.defectTickets.delete(db, ticketId);
  }
  for (final String questionId in ids) {
    await archiveQuestion(questionId);
  }
  return ticketIds.length;
}
