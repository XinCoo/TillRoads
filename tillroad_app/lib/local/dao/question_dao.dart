// T7 `questions` 的 DAO（本地优先架构第一轮）。
//
// 为什么单独一个文件而不是并进 table_daos.dart：
//   这张表是本轮唯一有**真实业务查询**的表 —— 查重（content_hash）、按范围随机抽题
//   （练习/模考）、按批次列题（题库页）。这些查询有索引顺序与随机性要求，
//   不像另外 8 张表那样「表名 + 主键」就能概括，混进去会把那个文件从
//   「一屏看清有哪些表」变成「一屏看不清任何东西」。
//
// 职责边界（与 dao_base.dart 一致）：**只做 CRUD 与查询**。
//   · 不做解析（在 services/local_import_service.dart）；
//   · 不做判分（在页面/服务层）；
//   · 不写同步队列（R4 才需要把本地题推回云端）。

import 'dart:convert';

import 'package:sqflite/sqflite.dart';

import '../../api/question_api.dart' show ImportBatch;
import '../question_hash.dart';
import 'dao_base.dart';
import 'sync_table_dao.dart';

/// `questions.source` 口径 —— 与后端 `GET /questions/practice` 的 `source` 参数一致。
///
/// 本地没有「别人的题」（题都在各自设备上），所以本地语义是：
///   · [mine]   我导入的题（`user_id = 当前用户 AND is_official = 0`）
///   · [public] 从云端拉下来的官方题（`is_official = 1`）
///   · [all]    两者并集
enum LocalQuestionSource { mine, public, all }

/// 一道本地题（题面 + 答案 + 解析，全部在本地）。
///
/// 与 `PracticeQuestion`（`lib/api/practice_api.dart`）的差别：
///   · 这个类**包含 answer/analysis**（本地判分要用），`PracticeQuestion` 只在
///     `hasAnswer` 时才带答案；
///   · 多了 `localId` / `syncState` / `batchId` 等同步与批次字段。
class LocalQuestion {
  const LocalQuestion({
    required this.localId,
    required this.userId,
    required this.type,
    required this.stem,
    required this.contentHash,
    required this.createdAt,
    required this.updatedAt,
    this.serverId,
    this.subjectId,
    this.knowledgeNodeId,
    this.batchId,
    this.importFilename,
    this.options = const <LocalQuestionOption>[],
    this.answer,
    this.analysis,
    this.formulaText,
    this.difficulty,
    this.tags = const <String>[],
    this.isSubjective = false,
    this.isOfficial = false,
    this.generationMeta = const <String, Object?>{},
    this.answerSpec = const <String, Object?>{},
    this.deletedAt,
    this.version = 1,
  });

  final String localId;
  final String? serverId;
  final String userId;
  final String? subjectId;
  final String? knowledgeNodeId;
  final String? batchId;
  final String? importFilename;

  /// 题型（`choice` / `multi` / `judge` / `fill` / `calculation` /
  /// `short_answer` / `essay` / `material` / `subjective`）。
  final String type;
  final String stem;
  final List<LocalQuestionOption> options;
  final String? answer;
  final String? analysis;
  final String? formulaText;
  final String? difficulty;
  final List<String> tags;
  final bool isSubjective;

  /// 是否是云端下发的官方题（公共题）。本地导入的题恒为 false。
  final bool isOfficial;
  final String contentHash;
  final Map<String, Object?> generationMeta;

  /// 判分规格 JSON（阶段5）：{answer_mode, blanks, blanks_unordered, rubric, review_status}。
  /// 走 [toRow] 持久化到 questions.answer_spec；解析失败降级为空 Map。
  final Map<String, Object?> answerSpec;
  final String createdAt;
  final String updatedAt;
  final String? deletedAt;
  final int version;

  /// 是否有可自动判分的答案（自由文本题型一律自评）。
  bool get hasAnswer => (answer ?? '').trim().isNotEmpty;

  /// 是否需要自由文本输入（与 `PracticeQuestion.wantsFreeText` 同口径）。
  bool get wantsFreeText =>
      type == 'fill' ||
      type == 'calculation' ||
      type == 'short_answer' ||
      type == 'essay' ||
      type == 'subjective' ||
      isSubjective;

  /// 从本地库的一行构造。JSON 列（options/tags/generation_meta）解析失败时
  /// **降级为空**而不是抛错：一条脏数据不该让整个题库页打不开。
  static LocalQuestion fromRow(Map<String, Object?> row) {
    return LocalQuestion(
      localId: row['local_id']! as String,
      serverId: row['server_id'] as String?,
      userId: (row['user_id'] as String?) ?? '',
      subjectId: row['subject_id'] as String?,
      knowledgeNodeId: row['knowledge_node_id'] as String?,
      batchId: row['batch_id'] as String?,
      importFilename: row['import_filename'] as String?,
      type: (row['type'] as String?) ?? 'choice',
      stem: (row['stem'] as String?) ?? '',
      options: _parseOptions(row['options']),
      answer: row['answer'] as String?,
      analysis: row['analysis'] as String?,
      formulaText: row['formula_text'] as String?,
      difficulty: row['difficulty'] as String?,
      tags: _parseTags(row['tags']),
      isSubjective: (row['is_subjective'] as int? ?? 0) != 0,
      isOfficial: (row['is_official'] as int? ?? 0) != 0,
      contentHash: (row['content_hash'] as String?) ?? '',
      generationMeta: _parseMap(row['generation_meta']),
      answerSpec: _parseMap(row['answer_spec']),
      createdAt: (row['created_at'] as String?) ?? '',
      updatedAt: (row['updated_at'] as String?) ?? '',
      deletedAt: row['deleted_at'] as String?,
      version: (row['version'] as int?) ?? 1,
    );
  }

  /// 转回可写入本地库的一行（JSON 列序列化回 TEXT）。
  Map<String, Object?> toRow() {
    return <String, Object?>{
      Col.localId: localId,
      Col.serverId: serverId,
      Col.syncState: SyncState.synced,
      'user_id': userId,
      'subject_id': subjectId,
      'knowledge_node_id': knowledgeNodeId,
      'batch_id': batchId,
      'import_filename': importFilename,
      'type': type,
      'stem': stem,
      'options': options.isEmpty
          ? null
          : jsonEncode(
              options.map((LocalQuestionOption o) => o.toJson()).toList(),
            ),
      'answer': answer,
      'analysis': analysis,
      'formula_text': formulaText,
      'difficulty': difficulty,
      'tags': tags.isEmpty ? null : jsonEncode(tags),
      'is_subjective': isSubjective ? 1 : 0,
      'is_official': isOfficial ? 1 : 0,
      'content_hash': contentHash,
      'generation_meta': generationMeta.isEmpty
          ? null
          : jsonEncode(generationMeta),
      'answer_spec': answerSpec.isEmpty ? null : jsonEncode(answerSpec),
      Col.createdAt: createdAt,
      Col.updatedAt: updatedAt,
      'deleted_at': deletedAt,
      Col.version: version,
    };
  }

  LocalQuestion copyWith({
    String? localId,
    String? serverId,
    String? userId,
    String? subjectId,
    String? knowledgeNodeId,
    String? batchId,
    String? importFilename,
    String? type,
    String? stem,
    List<LocalQuestionOption>? options,
    String? answer,
    String? analysis,
    String? formulaText,
    String? difficulty,
    List<String>? tags,
    bool? isSubjective,
    bool? isOfficial,
    String? contentHash,
    Map<String, Object?>? generationMeta,
    Map<String, Object?>? answerSpec,
    String? createdAt,
    String? updatedAt,
    String? deletedAt,
    int? version,
  }) {
    return LocalQuestion(
      localId: localId ?? this.localId,
      serverId: serverId ?? this.serverId,
      userId: userId ?? this.userId,
      subjectId: subjectId ?? this.subjectId,
      knowledgeNodeId: knowledgeNodeId ?? this.knowledgeNodeId,
      batchId: batchId ?? this.batchId,
      importFilename: importFilename ?? this.importFilename,
      type: type ?? this.type,
      stem: stem ?? this.stem,
      options: options ?? this.options,
      answer: answer ?? this.answer,
      analysis: analysis ?? this.analysis,
      formulaText: formulaText ?? this.formulaText,
      difficulty: difficulty ?? this.difficulty,
      tags: tags ?? this.tags,
      isSubjective: isSubjective ?? this.isSubjective,
      isOfficial: isOfficial ?? this.isOfficial,
      contentHash: contentHash ?? this.contentHash,
      generationMeta: generationMeta ?? this.generationMeta,
      answerSpec: answerSpec ?? this.answerSpec,
      createdAt: createdAt ?? this.createdAt,
      updatedAt: updatedAt ?? this.updatedAt,
      deletedAt: deletedAt ?? this.deletedAt,
      version: version ?? this.version,
    );
  }

  static List<LocalQuestionOption> _parseOptions(Object? raw) {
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

  static List<String> _parseTags(Object? raw) {
    if (raw == null) return const <String>[];
    try {
      final Object? decoded = raw is String ? jsonDecode(raw) : raw;
      if (decoded is! List) return const <String>[];
      return decoded.map((Object? e) => e.toString()).toList(growable: false);
    } catch (_) {
      return const <String>[];
    }
  }

  static Map<String, Object?> _parseMap(Object? raw) {
    if (raw == null) return const <String, Object?>{};
    try {
      final Object? decoded = raw is String ? jsonDecode(raw) : raw;
      if (decoded is! Map) return const <String, Object?>{};
      return decoded.map(
        (Object? k, Object? v) => MapEntry<String, Object?>(k.toString(), v),
      );
    } catch (_) {
      return const <String, Object?>{};
    }
  }
}

/// 一道题的选项（`options` JSON 数组的元素）。
///
/// 兼容三种历史形态（与后端 `normalizeOptions` 同口径）：
///   · `{"key":"A","text":"..."}`     —— 标准形态
///   · `{"A":"..."}`                  —— 单键对象（会被展开成 key/text）
///   · `"A. 文字"`                    —— 纯字符串
class LocalQuestionOption {
  const LocalQuestionOption({required this.key, required this.text});

  final String key;
  final String text;

  Map<String, Object?> toJson() => <String, Object?>{'key': key, 'text': text};

  static LocalQuestionOption? fromJson(Object? raw) {
    if (raw == null) return null;
    if (raw is String) {
      final String s = raw.trim();
      if (s.isEmpty) return null;
      // "A. 文字" / "A、文字" / "A 文字"
      final RegExpMatch? m = RegExp(r'^([A-Za-z]{1,2})\s*[.、．:：)）]?\s*(.*)$')
          .firstMatch(s);
      if (m != null) {
        return LocalQuestionOption(
          key: m.group(1)!.toUpperCase(),
          text: m.group(2) ?? '',
        );
      }
      return LocalQuestionOption(key: '', text: s);
    }
    if (raw is Map) {
      final Object? k = raw['key'];
      final Object? t = raw['text'];
      if (k != null) {
        return LocalQuestionOption(
          key: k.toString(),
          text: (t ?? '').toString(),
        );
      }
      // 单键对象 {"A": "文字"}
      if (raw.length == 1) {
        final String onlyKey = raw.keys.first.toString();
        return LocalQuestionOption(
          key: onlyKey,
          text: (raw[onlyKey] ?? '').toString(),
        );
      }
      return null;
    }
    return LocalQuestionOption(key: '', text: raw.toString());
  }

  @override
  String toString() => key.isEmpty ? text : '$key. $text';
}

/// T7 `questions` 的 DAO。
class QuestionDao extends SyncTableDao {
  const QuestionDao() : super(table: 'questions', primaryKey: Col.localId);

  // ── 写 ────────────────────────────────────────────────────────────────────

  /// 插入一道题（返回受影响行数）。
  Future<int> insertQuestion(DatabaseExecutor db, LocalQuestion q) =>
      insert(db, q.toRow());

  /// 批量插入（单事务 Batch）—— 111 道题的导入走这条。
  Future<int> insertQuestions(
    DatabaseExecutor db,
    List<LocalQuestion> questions,
  ) => insertAll(
    db,
    questions.map((LocalQuestion q) => q.toRow()).toList(growable: false),
  );

  /// 更新一道题。
  ///
  /// 刻意**不**改 `created_at` / `content_hash`：前者是列表排序基准，
  /// 后者是判重身份，改内容不改身份会让「重复导入」判重失效。
  Future<int> updateQuestion(
    DatabaseExecutor db,
    String localId,
    Map<String, Object?> values,
  ) {
    final Map<String, Object?> safe = Map<String, Object?>.of(values)
      ..remove('created_at')
      ..remove('content_hash')
      ..remove(Col.localId)
      ..[Col.updatedAt] = nowIso();
    return update(db, localId, safe);
  }

  /// 软删（`deleted_at` 置当前时间）。题库页的「删除」走这个。
  Future<int> archive(DatabaseExecutor db, String localId) {
    final String at = nowIso();
    return db.rawUpdate(
      'UPDATE $table SET deleted_at = ?, ${Col.updatedAt} = ? '
      'WHERE ${Col.localId} = ? AND deleted_at IS NULL',
      <Object?>[at, at, localId],
    );
  }
  /// 恢复（把 `deleted_at` 置回 NULL）。题库页「已删除 → 恢复」走这个。
  ///
  /// 与 [archive] 对称：按主键更新、返回受影响行数；已是未删除的行不会被重复计入。
  Future<int> restore(DatabaseExecutor db, String localId) {
    return db.rawUpdate(
      'UPDATE $table SET deleted_at = NULL, ${Col.updatedAt} = ? '
      'WHERE ${Col.localId} = ? AND deleted_at IS NOT NULL',
      <Object?>[nowIso(), localId],
    );
  }


  /// 云端题库首填/刷新用的幂等 upsert。
  ///
  /// 冲突判定优先用 `server_id`（同一道云端题），其次用 `content_hash`（换 id 重传的同题）。
  /// 三条保护规则：
  ///   · 本地 `sync_state != 0`（待推送 / 冲突）的行是用户尚未同步的编辑，
  ///     任何来源的云端行都不能覆盖它；
  ///   · 官方题（[isOfficial] / is_official=1）以云端为准；
  ///   · 私有题只覆盖云端对应且本地处于 synced 状态的行，
  ///     绝不把私有题写进 `user_id` 不同的本地行。
  ///
  /// 返回实际写入（新增 + 覆盖）的行数。
  Future<int> upsertCloudQuestion(
    DatabaseExecutor db,
    LocalQuestion question, {
    int? localSyncState,
  }) async {
    if (localSyncState != null && localSyncState != SyncState.synced) {
      return 0;
    }

    Map<String, Object?>? existing;
    final String? sid = question.serverId;
    if (sid != null && sid.isNotEmpty) {
      existing = await getByServerId(db, sid);
    }
    if (existing == null) {
      // 按 hash 找同题：未同步（pending/dirty）的本地行绝不覆盖，
      // 同 hash 云端行也不重复插入，保留用户的本地编辑。
      final Map<String, Object?>? byHash = await getByHashRaw(
        db,
        question.contentHash,
        // F4：查重必须带 user_id 边界，禁止把 A 账号的同题覆盖到 B 账号行上。
        userId: question.userId,
      );
      if (byHash != null) {
        if (byHash[Col.syncState] != SyncState.synced) return 0;
        existing = byHash;
      }
    }

    final int syncState =
        (existing?[Col.syncState] as int?) ?? SyncState.synced;
    if (syncState != SyncState.synced) return 0;

    if (existing == null) {
      await insertQuestion(db, question);
      return 1;
    }

    // 官方题以云端为准；私有题（非官方）始终保持本地已有的归属，
    // 只在 server_id 命中时同步更新内容（用户自己云端题的「最新」版本）。
    final Map<String, Object?> values =
        Map<String, Object?>.of(question.toRow())
          ..remove(Col.localId)
          ..remove(Col.createdAt)
          ..remove('content_hash');
    if (!question.isOfficial) {
      final bool sameServer =
          sid != null && sid == existing[Col.serverId] as String?;
      if (!sameServer) return 0;
      values.remove('user_id');
    }
    return update(db, existing[Col.localId]! as String, values);
  }

  // ── 读 ────────────────────────────────────────────────────────────────────

  /// 按展示 id（server_id ?? local_id）查一行，兼容两套 id 空间。
  ///
  /// 题库管理页的写路径需要判断一道题是本地私有题（server_id == null）
  /// 还是云端题，并拿到真正的 local_id 去软删/恢复。
  Future<LocalQuestion?> getByIdentity(
    DatabaseExecutor db,
    String id,
  ) async {
    final List<Map<String, Object?>> rows = await db.query(
      table,
      where: '${Col.localId} = ? OR ${Col.serverId} = ?',
      whereArgs: <Object?>[id, id],
      limit: 1,
    );
    return rows.isEmpty ? null : LocalQuestion.fromRow(rows.first);
  }

  /// 按 `content_hash` 查一道「未删除」的同题（查重）。
  ///
  /// [userId] 非空时只在该用户的题里查 —— 与后端 `findHashConflict` 的
  /// `WHERE content_hash = $1 AND deleted_at IS NULL` 相比多了一个用户维度：
  /// 本地库里官方题（is_official=1）和我的题可能碰巧同 hash，
  /// 它们的 user_id 不同，不应该互相判重。
  Future<LocalQuestion?> getByHash(
    DatabaseExecutor db,
    String contentHash, {
    String? userId,
  }) async {
    final List<String> clauses = <String>[
      'content_hash = ?',
      'deleted_at IS NULL',
    ];
    final List<Object?> args = <Object?>[contentHash];
    if (userId != null) {
      clauses.add('user_id = ?');
      args.add(userId);
    }
    final List<Map<String, Object?>> rows = await db.query(
      table,
      where: clauses.join(' AND '),
      whereArgs: args,
      limit: 1,
    );
    return rows.isEmpty ? null : LocalQuestion.fromRow(rows.first);
  }

  /// 按 content_hash 取原始行（含 sync_state），供 upsertCloudQuestion 判定
  /// 是否可安全覆盖；[userId] 非空时限定归属。
  Future<Map<String, Object?>?> getByHashRaw(
    DatabaseExecutor db,
    String contentHash, {
    String? userId,
  }) async {
    final List<String> clauses = <String>[
      'content_hash = ?',
      'deleted_at IS NULL',
    ];
    final List<Object?> args = <Object?>[contentHash];
    if (userId != null) {
      clauses.add('user_id = ?');
      args.add(userId);
    }
    final List<Map<String, Object?>> rows = await db.query(
      table,
      where: clauses.join(' AND '),
      whereArgs: args,
      limit: 1,
    );
    return rows.isEmpty ? null : rows.first;
  }

  /// 按 `content_hash` 查所有同题（含已软删），供导入时决定「恢复」还是「新增」。
  Future<List<LocalQuestion>> listByHash(
    DatabaseExecutor db,
    String contentHash, {
    String? userId,
  }) async {
    final List<String> clauses = <String>['content_hash = ?'];
    final List<Object?> args = <Object?>[contentHash];
    if (userId != null) {
      clauses.add('user_id = ?');
      args.add(userId);
    }
    final List<Map<String, Object?>> rows = await db.query(
      table,
      where: clauses.join(' AND '),
      whereArgs: args,
    );
    return rows.map(LocalQuestion.fromRow).toList(growable: false);
  }

  /// 某用户的全部题（未删除），按导入时间倒序。
  ///
  /// 排序与 `idx_local_q_user(user_id, created_at DESC)` 一致。
  Future<List<LocalQuestion>> listByUser(
    DatabaseExecutor db,
    String userId, {
    bool includeDeleted = false,
    int? limit,
    int? offset,
  }) async {
    return _listQuestions(
      db,
      where: <String, Object?>{
        'user_id': userId,
        if (!includeDeleted) 'deleted_at': null,
      },
      orderBy: 'created_at DESC, local_id DESC',
      limit: limit,
      offset: offset,
    );
  }
  /// 某用户的已删除题（题库管理页「已删除」档）。
  ///
  /// 与 [listByUser] 相反：只回 `deleted_at IS NOT NULL` 的墓碑，按删除时间倒序。
  Future<List<LocalQuestion>> listDeletedByUser(
    DatabaseExecutor db,
    String userId, {
    int? limit,
    int? offset,
  }) async {
    final List<Map<String, Object?>> rows = await db.rawQuery(
      'SELECT * FROM $table WHERE user_id = ? AND deleted_at IS NOT NULL '
      'ORDER BY deleted_at DESC, local_id DESC'
      '${limit != null ? ' LIMIT ?' : ''}'
      '${offset != null && limit != null ? ' OFFSET ?' : ''}',
      <Object?>[
        userId,
        ?limit,
        ?(offset != null && limit != null ? offset : null),
      ],
    );
    return rows.map(LocalQuestion.fromRow).toList(growable: false);
  }

  /// 题库管理页的「虚拟批次」。
  ///
  /// 本地没有 `import_batches` 表（不改表结构的硬约束），所以按
  /// `import_filename` 从 questions 表聚合出等价的批次列表：
  ///   · id / filename 都是文件名本身（页面原来的云端 batch id 语义作废）；
  ///   · questionCount 是**当前未删除**的题数（与云端账本语义不同，但本地口径
  ///     自洽 —— 删掉整批后这一档自然消失）；
  ///   · createdAt 取该文件名下最早一道题的 created_at。
  ///
  /// 手动建题没有 import_filename，WHERE 已排除，不会混进批次下拉。
  Future<List<ImportBatch>> listImportBatchesByUser(
    DatabaseExecutor db,
    String userId,
  ) async {
    final List<Map<String, Object?>> rows = await db.rawQuery(
      'SELECT import_filename, COUNT(*) AS question_count, '
      'MIN(created_at) AS first_imported_at '
      'FROM $table '
      'WHERE user_id = ? AND deleted_at IS NULL '
      "AND import_filename IS NOT NULL AND import_filename != '' "
      'GROUP BY import_filename '
      'ORDER BY first_imported_at DESC',
      <Object?>[userId],
    );
    return rows
        .map(
          (Map<String, Object?> row) => ImportBatch(
            id: row['import_filename']! as String,
            filename: row['import_filename']! as String,
            questionCount: (row['question_count'] as num?)?.toInt() ?? 0,
            createdAt: DateTime.tryParse(row['first_imported_at'] as String? ?? ''),
          ),
        )
        .toList(growable: false);
  }

  /// 按 `import_filename` 软删某用户的整批题（题库管理页「删除整批」）。
  ///
  /// 一次 rawUpdate 完成，返回实际影响行数；已是墓碑的行不会被重复计入。
  /// `updated_at` 口径与 [archive] 一致（都刷新为 nowIso()）。
  Future<int> archiveBatchByFilename(
    DatabaseExecutor db,
    String userId,
    String importFilename,
  ) {
    final String at = nowIso();
    return db.rawUpdate(
      'UPDATE $table SET deleted_at = ?, ${Col.updatedAt} = ? '
      'WHERE user_id = ? AND import_filename = ? AND deleted_at IS NULL',
      <Object?>[at, at, userId, importFilename],
    );
  }

  /// 题库管理页：按用户 + 多维筛选查题（本地 SQLite 版）。
  ///
  /// 与云端 `GET /questions` 对齐的四个维度：
  ///   · [subjectId] 科目；[types] 题型（多个为「或」）；[importFilename] 导入批次；
  ///   · [includeDeleted]=false 时只回未删除的题，true 时只回已删除的墓碑。
  ///
  /// 掌握度是 v7 起 `questions.mastery` 的可空列（三态，见 [setMastery]），
  /// 本方法不按掌握度过滤——页面若要「只看已掌握」走 [listByMastery]。
  Future<List<LocalQuestion>> listForManage(
    DatabaseExecutor db,
    String userId, {
    bool includeDeleted = false,
    String? subjectId,
    List<String>? types,
    String? importFilename,
    bool? hasAnswer,
    int? limit,
    int? offset,
  }) async {
    final List<String> clauses = <String>['user_id = ?'];
    final List<Object?> args = <Object?>[userId];
    if (includeDeleted) {
      clauses.add('deleted_at IS NOT NULL');
    } else {
      clauses.add('deleted_at IS NULL');
    }
    if (subjectId != null && subjectId.isNotEmpty) {
      clauses.add('subject_id = ?');
      args.add(subjectId);
    }
    if (importFilename != null && importFilename.isNotEmpty) {
      clauses.add('import_filename = ?');
      args.add(importFilename);
    }
    if (types != null && types.isNotEmpty) {
      clauses.add('type IN (${List<String>.filled(types.length, '?').join(',')})');
      args.addAll(types);
    }
    if (hasAnswer != null) {
      clauses.add(
        hasAnswer
            ? "(answer IS NOT NULL AND TRIM(answer) <> '')"
            : "(answer IS NULL OR TRIM(answer) = '')",
      );
    }
    final StringBuffer sql = StringBuffer(
      'SELECT * FROM $table WHERE ${clauses.join(' AND ')} '
      'ORDER BY ${includeDeleted ? 'deleted_at' : 'created_at'} DESC, local_id DESC',
    );
    if (limit != null) {
      sql.write(' LIMIT ?');
      args.add(limit);
      if (offset != null) {
        sql.write(' OFFSET ?');
        args.add(offset);
      }
    }
    final List<Map<String, Object?>> rows =
        await db.rawQuery(sql.toString(), args);
    return rows.map(LocalQuestion.fromRow).toList(growable: false);
  }

  // ── 掌握度（v7：questions.mastery 三态）────────────────────────────────────

  /// 设置一道题的掌握度（按本地题 id）。
  ///
  /// `true` → 1（已掌握）、`false` → 0（未掌握）、`null` → NULL（未标记，默认）。
  /// 与云端 `PATCH /questions/:id/mastery {mastered: bool}` 的三态语义一致；
  /// 本地只落 `mastery` 一列，不建 question_mastery 表，也不自动 +version
  /// （掌握度是用户标记，不参与同步乐观锁）。
  Future<int> setMastery(
    DatabaseExecutor db,
    String localId,
    bool? mastered,
  ) {
    return db.rawUpdate(
      'UPDATE $table SET mastery = ?, ${Col.updatedAt} = ? '
      'WHERE ${Col.localId} = ?',
      <Object?>[mastered == null ? null : (mastered ? 1 : 0), nowIso(), localId],
    );
  }

  /// 读一道题的掌握度；`null` 表示未标记。
  Future<bool?> getMastery(DatabaseExecutor db, String localId) async {
    final List<Map<String, Object?>> rows = await db.query(
      table,
      columns: <String>['mastery'],
      where: '${Col.localId} = ?',
      whereArgs: <Object?>[localId],
      limit: 1,
    );
    if (rows.isEmpty) return null;
    final Object? raw = rows.first['mastery'];
    if (raw == null) return null;
    return (raw as int) != 0;
  }

  /// 按掌握度列某用户的题（null = 只看未标记；非 null = 只看已掌握/未掌握）。
  ///
  /// 排序与 [listByUser] 一致；未删除的题才参与。
  Future<List<LocalQuestion>> listByMastery(
    DatabaseExecutor db,
    String userId,
    bool? mastered, {
    int? limit,
    int? offset,
  }) async {
    final List<Map<String, Object?>> rows = await db.query(
      table,
      where: 'user_id = ? AND deleted_at IS NULL AND mastery ${mastered == null ? 'IS NULL' : '= ?'}',
      whereArgs: <Object?>[
        userId,
        if (mastered != null) (mastered ? 1 : 0),
      ],
      orderBy: 'created_at DESC, local_id DESC',
      limit: limit,
      offset: offset,
    );
    return rows.map(LocalQuestion.fromRow).toList(growable: false);
  }


  /// 某科目下的题。
  Future<List<LocalQuestion>> listBySubject(
    DatabaseExecutor db,
    String subjectId, {
    String? userId,
    int? limit,
  }) async {
    return _listQuestions(
      db,
      where: <String, Object?>{
        'subject_id': subjectId,
        if (userId != null) 'user_id': userId,
      },
      orderBy: 'created_at DESC, local_id DESC',
      limit: limit,
    );
  }

  /// 某考点下的题。
  Future<List<LocalQuestion>> listByNode(
    DatabaseExecutor db,
    String knowledgeNodeId, {
    String? userId,
    int? limit,
  }) async {
    return _listQuestions(
      db,
      where: <String, Object?>{
        'knowledge_node_id': knowledgeNodeId,
        if (userId != null) 'user_id': userId,
      },
      orderBy: 'created_at DESC, local_id DESC',
      limit: limit,
    );
  }

  /// 某导入批次下的题（题库页按批次筛选 / 整批删除）。
  Future<List<LocalQuestion>> listByBatch(
    DatabaseExecutor db,
    String batchId, {
    bool includeDeleted = false,
  }) async {
    return _listQuestions(
      db,
      where: <String, Object?>{
        'batch_id': batchId,
        if (!includeDeleted) 'deleted_at': null,
      },
      orderBy: 'created_at ASC, local_id ASC',
    );
  }

  /// 计数：某用户的有效题数。
  Future<int> countByUser(
    DatabaseExecutor db,
    String userId, {
    bool includeDeleted = false,
    bool includeOfficial = true,
  }) async {
    final String where = includeDeleted
        ? (includeOfficial ? 'user_id = ?' : 'user_id = ? AND is_official = 0')
        : (includeOfficial
              ? 'user_id = ? AND deleted_at IS NULL'
              : 'user_id = ? AND deleted_at IS NULL AND is_official = 0');
    final List<Map<String, Object?>> rows = await db.rawQuery(
      'SELECT COUNT(*) AS n FROM $table WHERE $where',
      <Object?>[userId],
    );
    return (rows.first['n'] as int?) ?? 0;
  }

  /// 计数：同 hash 的题数（默认只数未删除的）。
  Future<int> countByHash(
    DatabaseExecutor db,
    String contentHash, {
    String? userId,
    bool includeDeleted = false,
  }) async {
    final List<String> clauses = <String>['content_hash = ?'];
    final List<Object?> args = <Object?>[contentHash];
    if (!includeDeleted) clauses.add('deleted_at IS NULL');
    if (userId != null) {
      clauses.add('user_id = ?');
      args.add(userId);
    }
    final List<Map<String, Object?>> rows = await db.rawQuery(
      'SELECT COUNT(*) AS n FROM $table WHERE ${clauses.join(' AND ')}',
      args,
    );
    return (rows.first['n'] as int?) ?? 0;
  }

  /// 本地还有没有题（首次启动迁移用：空库才拉云端私有题）。
  Future<bool> isEmptyForUser(DatabaseExecutor db, String userId) async =>
      await countByUser(db, userId) == 0;

  // ── 抽题（练习 / 模考）────────────────────────────────────────────────────

  /// 本地随机抽题。
  ///
  /// [range] 的三种形态对应 `practice_config_page` 的三级范围：
  ///   · 只给 [knowledgeNodeId] —— 知识点练习
  ///   · 只给 [subjectId]       —— 整科练习
  ///   · 都不给                 —— 全库练习
  ///
  /// [source] 决定抽谁：
  ///   · [LocalQuestionSource.mine]   —— 我导入的（is_official = 0）
  ///   · [LocalQuestionSource.public] —— 官方题（is_official = 1）
  ///   · [LocalQuestionSource.all]    —— 两者都抽
  ///
  /// 随机用 SQLite 的 `ORDER BY RANDOM()`：本地题库量级（几千题）下完全够用，
  /// 且不用把整表读进内存再洗牌。与后端 `mock_exams.create` 的
  /// `ORDER BY random() LIMIT $n` 语义一致。
  Future<List<LocalQuestion>> listForPractice(
    DatabaseExecutor db, {
    required String userId,
    String? subjectId,
    String? subjectAltId,
    String? knowledgeNodeId,
    String? knowledgeNodeAltId,
    int? count,
    LocalQuestionSource source = LocalQuestionSource.all,
    bool includeOfficialWhenMine = false,
    bool requireAnswer = false,
  }) async {
    final List<String> clauses = <String>['deleted_at IS NULL'];
    if (requireAnswer) {
      clauses.add("answer IS NOT NULL AND TRIM(answer) <> ''");
    }
    final List<Object?> args = <Object?>[];

    // 范围。subject_id / knowledge_node_id 可能来自两套 id 空间：云端
    // server_id（下拉给的 wire id）或本地 local_id（导入题实际存的）。
    // 两个都认，避免「下拉 id 与题目存的值不同」导致 0 命中。
    if (knowledgeNodeId != null && knowledgeNodeId.isNotEmpty) {
      final String? alt = knowledgeNodeAltId;
      if (alt != null && alt.isNotEmpty && alt != knowledgeNodeId) {
        clauses.add('(knowledge_node_id = ? OR knowledge_node_id = ?)');
        args.add(knowledgeNodeId);
        args.add(alt);
      } else {
        clauses.add('knowledge_node_id = ?');
        args.add(knowledgeNodeId);
      }
    } else if (subjectId != null && subjectId.isNotEmpty) {
      final String? alt = subjectAltId;
      if (alt != null && alt.isNotEmpty && alt != subjectId) {
        clauses.add('(subject_id = ? OR subject_id = ?)');
        args.add(subjectId);
        args.add(alt);
      } else {
        clauses.add('subject_id = ?');
        args.add(subjectId);
      }
    }

    // 来源
    switch (source) {
      case LocalQuestionSource.mine:
        clauses.add('user_id = ?');
        args.add(userId);
        if (!includeOfficialWhenMine) clauses.add('is_official = 0');
      case LocalQuestionSource.public:
        clauses.add('is_official = 1');
      case LocalQuestionSource.all:
        // 我的题 + 官方题：官方题的 user_id 是下载它的那个用户，所以这里
        // 不能只按 user_id 过滤，要用 (user_id = ? OR is_official = 1)。
        clauses.add('(user_id = ? OR is_official = 1)');
        args.add(userId);
    }

    final String sql =
        'SELECT * FROM $table WHERE ${clauses.join(' AND ')} '
        'ORDER BY RANDOM()${count != null ? ' LIMIT ?' : ''}';
    if (count != null) args.add(count);

    final List<Map<String, Object?>> rows = await db.rawQuery(sql, args);
    return rows.map(LocalQuestion.fromRow).toList(growable: false);
  }

  /// 抽题范围内实际有多少道（练习题量不足时提示「只有 N 道」用）。
  Future<int> countForPractice(
    DatabaseExecutor db, {
    required String userId,
    String? subjectId,
    String? subjectAltId,
    String? knowledgeNodeId,
    String? knowledgeNodeAltId,
    LocalQuestionSource source = LocalQuestionSource.all,
    bool includeOfficialWhenMine = false,
    bool requireAnswer = false,
  }) async {
    final List<String> clauses = <String>['deleted_at IS NULL'];
    if (requireAnswer) {
      clauses.add("answer IS NOT NULL AND TRIM(answer) <> ''");
    }
    final List<Object?> args = <Object?>[];

    // 双 id 匹配：与 listForPractice 同口径（wire id 与本地 local_id 都认）。
    if (knowledgeNodeId != null && knowledgeNodeId.isNotEmpty) {
      final String? alt = knowledgeNodeAltId;
      if (alt != null && alt.isNotEmpty && alt != knowledgeNodeId) {
        clauses.add('(knowledge_node_id = ? OR knowledge_node_id = ?)');
        args.add(knowledgeNodeId);
        args.add(alt);
      } else {
        clauses.add('knowledge_node_id = ?');
        args.add(knowledgeNodeId);
      }
    } else if (subjectId != null && subjectId.isNotEmpty) {
      final String? alt = subjectAltId;
      if (alt != null && alt.isNotEmpty && alt != subjectId) {
        clauses.add('(subject_id = ? OR subject_id = ?)');
        args.add(subjectId);
        args.add(alt);
      } else {
        clauses.add('subject_id = ?');
        args.add(subjectId);
      }
    }

    switch (source) {
      case LocalQuestionSource.mine:
        clauses.add('user_id = ?');
        args.add(userId);
        if (!includeOfficialWhenMine) clauses.add('is_official = 0');
      case LocalQuestionSource.public:
        clauses.add('is_official = 1');
      case LocalQuestionSource.all:
        clauses.add('(user_id = ? OR is_official = 1)');
        args.add(userId);
    }

    final List<Map<String, Object?>> rows = await db.rawQuery(
      'SELECT COUNT(*) AS n FROM $table WHERE ${clauses.join(' AND ')}',
      args,
    );
    return (rows.first['n'] as int?) ?? 0;
  }

  /// 按考点/科目分组统计题量（练习范围选择器显示「本考点 12 题」用）。
  ///
  /// 返回 `{scope_id: count}`。分组列由 [byNode] 决定。
  Future<Map<String, int>> countGrouped(
    DatabaseExecutor db, {
    required String userId,
    bool byNode = false,
    LocalQuestionSource source = LocalQuestionSource.all,
  }) async {
    final String col = byNode ? 'knowledge_node_id' : 'subject_id';
    final String sourceClause = switch (source) {
      LocalQuestionSource.mine => 'user_id = ? AND is_official = 0',
      LocalQuestionSource.public => 'is_official = 1',
      LocalQuestionSource.all => '(user_id = ? OR is_official = 1)',
    };
    final List<Map<String, Object?>> rows = await db.rawQuery(
      'SELECT $col AS scope, COUNT(*) AS n FROM $table '
      'WHERE deleted_at IS NULL AND $col IS NOT NULL AND $sourceClause '
      'GROUP BY $col',
      <Object?>[userId],
    );
    final Map<String, int> out = <String, int>{};
    for (final Map<String, Object?> r in rows) {
      final Object? scope = r['scope'];
      if (scope == null) continue;
      out[scope.toString()] = (r['n'] as int?) ?? 0;
    }
    return out;
  }

  // ── 内部 ──────────────────────────────────────────────────────────────────

  /// `where` 里值为 null 时表示 `IS NULL`（[LocalQuery] 会跳过 null，这里需要保留）。
  Future<List<LocalQuestion>> _listQuestions(
    DatabaseExecutor db, {
    required Map<String, Object?> where,
    String? orderBy,
    int? limit,
    int? offset,
  }) async {
    final List<String> clauses = <String>[];
    final List<Object?> args = <Object?>[];
    where.forEach((String column, Object? value) {
      if (value == null) {
        clauses.add('$column IS NULL');
      } else {
        clauses.add('$column = ?');
        args.add(toLocalValue(value));
      }
    });
    final List<Map<String, Object?>> rows = await db.query(
      table,
      where: clauses.isEmpty ? null : clauses.join(' AND '),
      whereArgs: args.isEmpty ? null : args,
      orderBy: orderBy,
      limit: limit,
      offset: offset,
    );
    return rows.map(LocalQuestion.fromRow).toList(growable: false);
  }
}

/// 便捷：算一道题的 content_hash（调用点不必同时 import 两个文件）。
String contentHashOf({
  required String stem,
  Object? options,
  String? formulaText,
}) => normalizeQuestionText(stem, options, formulaText);
