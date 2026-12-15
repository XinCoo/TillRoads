// 删题级联 deleting a local question → deleting its linked local defect tickets.
//
// 第二轮缺陷单本地化·批次2/3：
//   - 老数据：缺陷单 1:1 关联题（`defect_tickets.question_local_id`）；
//   - 新数据：多对多关联（`defect_questions` 关联表）。
// 删除本地题时，必须先告诉用户「该题关联 N 个缺陷单，删除后将同步删除这些缺陷单」，
// 拿到确认后才物理删除缺陷单及其 actions / verifications / 关联行。
//
// 为什么独立成文件：级联跨四张表 + 需要事务，放页面里会变成一大坨难以测试的
// 过程代码。这里的 [countLinkedTickets] / [deleteQuestionsWithTickets] 只依赖
// DatabaseExecutor，可以在宿主 SQLite（sqflite_common_ffi）里直接单测。

import 'package:sqflite/sqflite.dart';

import 'dao/dao_base.dart' show Col;
import 'dao/defect_questions_dao.dart' show DefectQuestionsDao;
import 'dao/table_daos.dart' show LocalDaos;

/// 关联题的两条路径合并成「题 local_id → 缺陷单 local_id 集合」。
///
/// 同一道题既可能出现在 `defect_tickets.question_local_id`（v5 老单），
/// 也可能出现在 `defect_questions.question_local_id`（v6 多对多）；用 UNION
/// 去重，避免一张单被两条路径各算一次。
Future<Map<String, List<String>>> _linkedTicketIdsByQuestion(
  DatabaseExecutor db,
  Iterable<String> questionLocalIds,
) async {
  final List<String> ids = questionLocalIds.toList();
  if (ids.isEmpty) return <String, List<String>>{};
  final String placeholders = List<String>.filled(ids.length, '?').join(', ');
  final List<Map<String, Object?>> rows = await db.rawQuery(
    'SELECT question_local_id, ${Col.localId} AS ticket_id FROM ('
    '  SELECT question_local_id, local_id FROM defect_tickets '
    '    WHERE question_local_id IN ($placeholders) '
    '  UNION '
    '  SELECT question_local_id, defect_ticket_local_id AS local_id '
    '    FROM defect_questions WHERE question_local_id IN ($placeholders)'
    ') GROUP BY question_local_id, ticket_id',
    <Object?>[...ids, ...ids],
  );
  final Map<String, List<String>> out = <String, List<String>>{};
  for (final Map<String, Object?> row in rows) {
    final Object? qid = row['question_local_id'];
    final Object? tid = row['ticket_id'];
    if (qid is String && tid is String) {
      (out[qid] ??= <String>[]).add(tid);
    }
  }
  return out;
}

/// 统计 [questionLocalIds] 中每道题关联的缺陷单数量（未删题前调用）。
///
/// 用一次 `IN (...)` 查询避免逐题往返；返回的 map 只包含「有关联」的题，
/// 没命中的题不写入，调用方用 `map[localId] ?? 0` 即可。
Future<Map<String, int>> countLinkedTickets(
  DatabaseExecutor db,
  Iterable<String> questionLocalIds,
) async {
  final Map<String, List<String>> byQuestion =
      await _linkedTicketIdsByQuestion(db, questionLocalIds);
  return <String, int>{
    for (final MapEntry<String, List<String>> entry in byQuestion.entries)
      entry.key: entry.value.length,
  };
}

/// 删除题 + 级联删除其关联缺陷单（含 actions / verifications / 关联行）。
///
/// 顺序（全部在 [db] 事务里由调用方包好）：
///   1. 反查 `defect_tickets.question_local_id` 与 `defect_questions` 两条路径
///      命中的缺陷单 local_id（去重）；
///   2. 逐单删 actions、verifications、defect_questions 关联行，再物理删 defect_tickets；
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
  final Map<String, List<String>> byQuestion =
      await _linkedTicketIdsByQuestion(db, ids);
  final Set<String> ticketIds = <String>{
    for (final List<String> ticketList in byQuestion.values) ...ticketList,
  };
  const DefectQuestionsDao linksDao = DefectQuestionsDao();
  for (final String ticketId in ticketIds) {
    await LocalDaos.actions.deleteByTicketLocalId(db, ticketId);
    await LocalDaos.verifications.deleteByTicketLocalId(db, ticketId);
    await linksDao.deleteByTicket(db, ticketId);
    await LocalDaos.defectTickets.delete(db, ticketId);
  }
  for (final String questionId in ids) {
    await archiveQuestion(questionId);
  }
  return ticketIds.length;
}
