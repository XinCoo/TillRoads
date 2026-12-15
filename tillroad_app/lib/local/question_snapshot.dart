// 缺陷单题面快照工具（第二轮：缺陷单本地化，Q2）。
//
// 为什么需要它：第一轮缺陷单只有 question_id（且存的是云端 server_id），
// 题目被删（软删或物理删）后题面就找不回来了。第二轮按决策 Q2 在缺陷单上
// 冗余一份题面（stem/options/answer/type 的 JSON 文本列），建单时写入，
// 之后详情页优先读快照，脱题后仍可显示。

import 'dart:convert';

import 'package:sqflite/sqflite.dart';


import 'dao/table_daos.dart';


/// 从本地 questions 表构造一份题面快照。
///
/// [questionLocalId] 必须是本地 questions.local_id；找不到（含软删行）时
/// 返回 null，调用方据此决定「不写快照」还是「提示题不存在」。
Future<QuestionSnapshot?> buildQuestionSnapshot(
  DatabaseExecutor db,
  String questionLocalId,
) async {
  final List<Map<String, Object?>> rows = await db.query(
    'questions',
    columns: <String>['local_id', 'type', 'stem', 'options', 'answer'],
    where: 'local_id = ?',
    whereArgs: <Object?>[questionLocalId],
    limit: 1,
  );
  if (rows.isEmpty) return null;
  final Map<String, Object?> row = rows.first;

  // options 在本地库里是 JSON TEXT（形如 [{"key":"A","text":"..."}]），
  // 原样存入快照即可——读取端统一按同一套 JSON 解析。
  final String? optionsRaw = row['options'] as String?;
  final String options = (optionsRaw == null || optionsRaw.isEmpty) ? '[]' : optionsRaw;

  return QuestionSnapshot(
    questionLocalId: questionLocalId,
    stem: (row['stem'] as String?) ?? '',
    options: options,
    answer: (row['answer'] as String?) ?? '',
    questionType: (row['type'] as String?) ?? '',
  );
}

/// 把快照写进缺陷单（同时写 question_local_id）。
Future<int> writeQuestionSnapshot(
  DatabaseExecutor db,
  String ticketLocalId,
  QuestionSnapshot snapshot,
) {
  return const DefectTicketsDao().writeSnapshots(
    db,
    ticketLocalId,
    questionLocalId: snapshot.questionLocalId,
    stemSnapshot: snapshot.stem,
    optionsSnapshot: snapshot.options,
    answerSnapshot: snapshot.answer,
    questionTypeSnapshot: snapshot.questionType,
  );
}

/// 题面快照的纯数据载体。JSON 序列化只用于日志/调试，落库由 DAO 直接写列。
class QuestionSnapshot {
  const QuestionSnapshot({
    required this.questionLocalId,
    required this.stem,
    required this.options,
    required this.answer,
    required this.questionType,
  });

  final String questionLocalId;
  final String stem;

  /// options 的 JSON 文本（与 questions.options 同形状）。
  final String options;
  final String answer;
  final String questionType;

  /// 便于渲染的 options 列表。解析失败降级为空列表。
  List<Map<String, Object?>> get parsedOptions {
    try {
      final Object? decoded = jsonDecode(options);
      if (decoded is List) {
        return decoded
            .whereType<Map<String, Object?>>()
            .map((Map<String, Object?> o) => <String, Object?>{
                  'key': o['key'] ?? '',
                  'text': o['text'] ?? '',
                })
            .toList(growable: false);
      }
    } catch (_) {
      // 快照损坏不当作致命错误，渲染端按「无选项」显示。
    }
    return const <Map<String, Object?>>[];
  }
}

/// 兼容旧数据：读取时把快照行转成可读结构；快照为空返回 null。
QuestionSnapshot? snapshotFromRow(QuestionSnapshotRow? row) {
  if (row == null || !row.hasSnapshot) return null;
  return QuestionSnapshot(
    questionLocalId: row.questionLocalId ?? '',
    stem: row.stem ?? '',
    options: row.options ?? '[]',
    answer: row.answer ?? '',
    questionType: row.questionType ?? '',
  );
}
