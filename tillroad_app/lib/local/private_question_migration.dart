// 首次启动私有题迁移（任务 F：升级兼容）。
//
// 背景：R2 起「我导入的题」只存本地（`questions` 表 + `is_official = 0`），
// 云端 `GET /questions` 默认只返回官方题。于是**升级用户**会出现一个缺口：
// 他在旧版本（题还在云端的时候）导入过的私有题，本地库里一道都没有，
// 升级后题库页看起来像被清空了。
//
// 本文件只做一件事：**本地一道私有题都没有**时，把云端还留着的私有题
// 一次性拉到本地；拉过一次之后用 `local_meta` 标记，不再重复拉。
//
// 三条设计约束：
//   1. **不动后端**（任务书硬约束：导入管线的后端端点保留但前端不用）。
//      所以只能读 `GET /questions?scope=mine` 这个**已存在**的列表端点。
//   2. **列表端点不含 answer/analysis**（见 `server/routes/questions.mjs`
//      的列表分支，只有 `questionPayload` 才带答案）。本地判分必须要答案，
//      所以每题还要补一次 `GET /questions/:id` 详情。为了不把启动拖成
//      几百个请求，详情补拉有上限（[kPrivateMigrateMaxDetails]）。
//   3. **失败不阻塞启动**：任何异常都只记日志并返回失败结果，绝不 throw
//      到 `main()`（任务书 A2 的降级原则）。下次启动会重试。

import 'dart:convert';

import 'package:sqflite/sqflite.dart' show Database;

import '../api/api_client.dart';
import '../config/api_config.dart' show hasApiToken, kDemoUserId;
import '../logging/app_logger.dart';
import 'dao/local_meta_dao.dart';
import 'dao/question_dao.dart';
import 'dao/table_daos.dart';
import 'first_fill.dart' show kFillMaxPages, kFillPageSize, kLocalDataRevision;
import 'local_db.dart';
import 'question_hash.dart' show questionContentHash;
import 'write_queue.dart' show newLocalId;

/// `local_meta` 键：私有题迁移是否已经做过（'1' = 做过）。
///
/// 用 `sync.<resource>.<field>` 前缀（与 [MetaKey.sync] 同一约定），
/// 这样将来 R3 的全量对账按前缀扫水位时能一并看到它。
const String kPrivateQuestionMigratedKey = 'sync.private_questions.migrated';

/// 最多补拉多少条详情。
///
/// 用户自述「云端没什么题」，这条路径在多数设备上就是**空操作**；
/// 但万一有历史用户存了几百道，逐题详情会让首屏之后的启动期多出几百个
/// 请求（每个 ~100–300ms）。取 500：既覆盖正常量级，又不至于让弱网
/// 下的启动背景任务跑十几分钟。超出的题只写列表字段（无答案），
/// 在日志里明说，不静默丢。
const int kPrivateMigrateMaxDetails = 500;

/// 迁移结果（日志 / 测试用；页面不展示）。
class PrivateQuestionMigrationResult {
  const PrivateQuestionMigrationResult({
    required this.ran,
    this.reason,
    this.remote = 0,
    this.inserted = 0,
    this.duplicated = 0,
    this.detailMissing = 0,
    this.error,
  });

  /// 是否真的走了「探测云端 + 写库」这条路径。
  final bool ran;

  /// 没跑时的原因（`skipped_no_token` / `already_migrated` /
  /// `skipped_local_not_empty`）。跑了则为 null。
  final String? reason;

  /// 云端返回的私有题条数。
  final int remote;

  /// 实际写入本地的条数。
  final int inserted;

  /// 因本地已有同 `content_hash` 而跳过的条数。
  final int duplicated;

  /// 列表里有、但详情没拉到（超出上限或单条失败）的条数。
  final int detailMissing;

  /// 失败原因（成功或跳过时为 null）。
  final String? error;

  @override
  String toString() =>
      'PrivateQuestionMigrationResult(ran: $ran, reason: $reason, '
      'remote: $remote, inserted: $inserted, duplicated: $duplicated, '
      'detailMissing: $detailMissing, error: $error)';
}

/// 首次启动把云端私有题拉进本地（任务 F1/F2）。
///
/// [client] 仅供测试注入（此时跳过 token 检查，也不关闭它）；
/// 生产路径不传，内部自建并在结束时关闭。
Future<PrivateQuestionMigrationResult> migratePrivateQuestions({
  ApiClient? client,
}) async {
  final bool ownsClient = client == null;
  final ApiClient api = client ?? ApiClient();
  try {
    // 没有 token 就没有「我的题」——`scope=mine` 在后端是
    // `owner_user_id = authUserId`，无 token 时恒为空集。
    if (ownsClient && !hasApiToken) {
      return const PrivateQuestionMigrationResult(
        ran: false,
        reason: 'skipped_no_token',
      );
    }

    final Database db = await LocalDb.instance.database;

    // F2：做过就不再重复拉。标记只在「真的探测过一次云端」之后写，
    // 见下面两处 setMeta。
    final String? flag =
        await LocalDaos.meta.getMeta(db, kPrivateQuestionMigratedKey);
    if (flag == '1') {
      return const PrivateQuestionMigrationResult(
        ran: false,
        reason: 'already_migrated',
      );
    }

    const QuestionDao qdao = QuestionDao();
    final String userId = kDemoUserId;

    // F1 的前半条件：本地 questions 表「空」。
    //
    // 必须显式 `includeOfficial: false`：`countByUser` 默认把官方题也算进来，
    // 而首填（`ensureInitialData`）会把官方题写进这张表。用默认口径的话，
    // 只要云端有官方题，这个判定就**永远为假**，迁移一次也不会触发。
    final int localMine =
        await qdao.countByUser(db, userId, includeOfficial: false);
    if (localMine > 0) {
      // 本地已经有自己的题（用户在新版本里导入过），F1 的前提不成立。
      // 刻意**不写标记**：这是一次纯本地 COUNT，零成本，留着以后仍然可以
      // 在「本地被清空」的场景下走迁移。
      return const PrivateQuestionMigrationResult(
        ran: false,
        reason: 'skipped_local_not_empty',
      );
    }

    AppLogger.instance.info('MIGRATE', '本地没有私有题，开始探测云端私有题');

    // ── ① 列表分页：`scope=mine` ─────────────────────────────────────────
    final List<Map<String, Object?>> items = <Map<String, Object?>>[];
    int offset = 0;
    for (int page = 0; page < kFillMaxPages; page++) {
      final Object? raw = await api.get(
        '/questions',
        query: <String, String>{
          'scope': 'mine',
          'limit': '$kFillPageSize',
          'offset': '$offset',
        },
      );
      final List<Map<String, Object?>> batch = _items(raw);
      items.addAll(batch);
      // 终止条件只能是「本页不足一页」：这个端点的 `total` 就是
      // `items.length`（假 total），拿它判断会误以为只有一页。
      if (batch.length < kFillPageSize) break;
      offset += batch.length;
    }

    if (items.isEmpty) {
      // F3：多数用户就是这种情况——云端早没题了。标记一次，之后不再探测。
      await LocalDaos.meta.setMeta(db, kPrivateQuestionMigratedKey, '1');
      AppLogger.instance.info('MIGRATE', '云端没有私有题，迁移为空操作');
      return const PrivateQuestionMigrationResult(ran: true, remote: 0);
    }

    // ── ② 逐题补详情（列表不带 answer/analysis，本地判分要用）─────────────
    final List<Map<String, Object?>> details = <Map<String, Object?>>[];
    int detailMissing = 0;
    for (int i = 0; i < items.length; i++) {
      if (i >= kPrivateMigrateMaxDetails) {
        detailMissing = items.length - i;
        AppLogger.instance.warn(
          'MIGRATE',
          '详情补拉已达上限 $kPrivateMigrateMaxDetails 条，剩余 $detailMissing 条只写列表字段（无答案）',
        );
        details.addAll(items.sublist(i));
        break;
      }
      final String? id = _text(items[i]['id']);
      if (id == null) {
        detailMissing++;
        continue;
      }
      try {
        final Object? raw = await api.get('/questions/${Uri.encodeComponent(id)}');
        details.add(_asObject(raw) ?? items[i]);
      } catch (e) {
        // 单题失败不拖垮整次迁移：用列表字段先落一行（缺答案），
        // 用户至少能在题库页看到这道题；R3 的对账会补齐。
        detailMissing++;
        AppLogger.instance.warn('MIGRATE', '题 $id 详情拉取失败：$e');
        details.add(items[i]);
      }
    }

    // ── ③ 写库（去重 + 单事务批量插入）────────────────────────────────────
    final Set<String> seen = <String>{};
    final List<LocalQuestion> rows = <LocalQuestion>[];
    int duplicated = 0;
    for (final Map<String, Object?> json in details) {
      final LocalQuestion q = _toLocalQuestion(json, userId);
      if (q.stem.isEmpty) continue;
      if (!seen.add(q.contentHash)) {
        duplicated++;
        continue;
      }
      rows.add(q);
    }

    if (rows.isNotEmpty) {
      await db.transaction((txn) async {
        await qdao.insertQuestions(txn, rows);
      });
    }

    // F2：标记「已经拉过」。写标记与写题**不在同一个事务**里是有意的：
    // 标记只是「别再重复探测」，即使这里失败，下次最多重复插一批同 hash 的
    // 题——它们会被下一轮的 `seen`/查重挡掉，不会产生重复行。
    await LocalDaos.meta.setMeta(db, kPrivateQuestionMigratedKey, '1');

    if (rows.isNotEmpty) {
      // 页面监听这个版本号（与首填同一套机制），收到就重读本地表，
      // 用户不需要下拉刷新就能在题库页看到迁移进来的题。
      kLocalDataRevision.value++;
    }

    AppLogger.instance.info(
      'MIGRATE',
      '私有题迁移完成：云端 ${items.length} 条，写入 ${rows.length} 条，'
      '重复 $duplicated 条，缺详情 $detailMissing 条',
    );
    return PrivateQuestionMigrationResult(
      ran: true,
      remote: items.length,
      inserted: rows.length,
      duplicated: duplicated,
      detailMissing: detailMissing,
    );
  } catch (e) {
    // 任务书 A2：迁移失败只降级，不 throw（否则会把启动链打断，
    // 连带 pushOnStartup / 一致性校验都不跑了）。
    AppLogger.instance.warn('MIGRATE', '私有题迁移失败，跳过：$e');
    return PrivateQuestionMigrationResult(ran: true, error: '$e');
  } finally {
    if (ownsClient) api.close();
  }
}

/// 云端题（列表或详情）→ 本地行。
///
/// 与 `local_import.dart` 的写入路径刻意不同的一点：[LocalQuestion.localId]
/// 用随机 UUID 而不是云端 id。原因是 `server_id` 已经单独存了云端 id，
/// 而 `local_id` 是本地同步身份，保持「本地新建行用随机 UUID」的统一口径
/// （见 `first_fill.dart` 文件头第 4 条：那里只有**同步表**才让 local_id ≡
/// server_id，questions 不属于那 8 张同步表）。
LocalQuestion _toLocalQuestion(Map<String, Object?> json, String userId) {
  final String? id = _text(json['id']);
  final String stem = _text(json['stem']) ?? '';

  // 题型必须是本地认识的 9 个之一：`listForPractice` / 作答页按题型
  // 分支渲染，一个云端脏值（比如历史版本的 'single'）会让整道题渲染不出来。
  final String type = _normalizeType(_text(json['type']));

  final List<LocalQuestionOption> options = <LocalQuestionOption>[];
  final Object? rawOptions = json['options'];
  if (rawOptions is List) {
    for (final Object? o in rawOptions) {
      final LocalQuestionOption? opt = LocalQuestionOption.fromJson(o);
      if (opt != null) options.add(opt);
    }
  }

  final List<String> tags = <String>[];
  final Object? rawTags = json['tags'];
  if (rawTags is List) {
    for (final Object? t in rawTags) {
      final String? s = _text(t);
      if (s != null) tags.add(s);
    }
  }

  final String? formula = _text(json['formula_text']);
  // 云端有 content_hash 就用它（后端用同一套归一化算的），
  // 没有才本地补算——这样「迁移进来的题」与「本地导入的同一道题」
  // 命中同一个 hash，重复导入时能正常判重。
  final String hash = _text(json['content_hash']) ??
      questionContentHash(
        stem,
        options: options.isEmpty
            ? null
            : options.map((LocalQuestionOption o) => o.toJson()).toList(),
        formula: formula,
      );

  final String now = DateTime.now().toUtc().toIso8601String();
  return LocalQuestion(
    localId: newLocalId(),
    // `server_id` 是「这行对应云端哪条」的唯一凭据：详情页编辑、删除
    // 都靠它（云端存在时走云端 API，不存在时才是纯本地题）。
    serverId: id,
    userId: userId,
    subjectId: _text(json['subject_id']),
    knowledgeNodeId: _text(json['knowledge_node_id']),
    // 列表与详情响应都**不带** batch_id / 文件名（见 server 的
    // `questionPayload`），所以迁移进来的题无法归到导入批次。
    // 题库页的「按批次筛选」因此看不到它们——这是端点字段决定的，
    // 不是漏写；要补需要后端加字段，本轮不改后端（任务书硬约束）。
    batchId: null,
    importFilename: null,
    type: type,
    stem: stem,
    options: options,
    answer: _text(json['answer']),
    analysis: _text(json['analysis']),
    formulaText: formula,
    difficulty: _text(json['difficulty']),
    tags: tags,
    isSubjective: json['is_subjective'] == true || type == 'subjective',
    // 私有题：`scope=mine` 拿到的就是自己的题，恒 `is_official = false`。
    isOfficial: false,
    contentHash: hash,
    createdAt: _text(json['created_at']) ?? now,
    updatedAt: _text(json['updated_at']) ?? now,
    version: _asInt(json['version'], 1),
  );
}

/// 与 `server/import/json_import.mjs` 的 `KNOWN_TYPES` 一致的 9 种题型。
const List<String> _kKnownTypes = <String>[
  'choice',
  'multi',
  'judge',
  'fill',
  'calculation',
  'short_answer',
  'subjective',
  'essay',
  'material',
];

String _normalizeType(String? raw) {
  final String t = (raw ?? '').trim();
  if (_kKnownTypes.contains(t)) return t;
  // 认不出来就按单选处理：它是渲染分支最保守的一种（选项 + 单答案），
  // 比落成主观题（要自评）对用户更省事。
  return 'choice';
}

/// 取 `{items: [...]}` 里的数组；兼容裸数组（与 `first_fill.extractItems` 同口径）。
List<Map<String, Object?>> _items(Object? raw) {
  final List<Object?> list = raw is List
      ? raw
      : (raw is Map && raw['items'] is List ? raw['items']! as List : const <Object?>[]);
  final List<Map<String, Object?>> out = <Map<String, Object?>>[];
  for (final Object? e in list) {
    final Map<String, Object?>? m = _asObject(e);
    if (m != null) out.add(m);
  }
  return out;
}

Map<String, Object?>? _asObject(Object? raw) {
  if (raw is Map<String, Object?>) return raw;
  if (raw is Map) {
    return <String, Object?>{
      for (final MapEntry<Object?, Object?> e in raw.entries)
        '${e.key}': e.value,
    };
  }
  // `ApiClient` 解出来就是 JSON map，但为防御未知包装（比如某些代理
  // 会把响应包一层 `{data: {...}}`），这里再认一次 `data`。
  if (raw is String && raw.trim().startsWith('{')) {
    try {
      final Object? decoded = jsonDecode(raw);
      return _asObject(decoded);
    } catch (_) {
      return null;
    }
  }
  return null;
}

String? _text(Object? value) {
  if (value == null) return null;
  final String s = '$value'.trim();
  return s.isEmpty ? null : s;
}

int _asInt(Object? value, int fallback) {
  if (value is int) return value;
  if (value is num) return value.toInt();
  if (value is String) return int.tryParse(value.trim()) ?? fallback;
  return fallback;
}
