// 本地导入：`.json` / `.tillroad` 文件 → 本地 `questions` 表，全程不联网。
//
// ── 为什么走本地（本文件的第 1 设计前提）────────────────────────────────────
//   · 导入是「一次性写一大批行」的场景：111 道题一次 base64 上传约 1~3 MB 请求体，
//     走云端要串起 编解码 → 上传 → 服务端解析 → 服务端逐题查重 → 服务端入库
//     → 再全量拉回本地 六个环节，任一环超时（后端 `_importTimeoutSeconds` = 60s）
//     用户就得从头再来；
//   · 解析规则本身不需要服务端：题型映射、选项归一化、查重口径（`content_hash`）
//     在客户端都有逐字节等价的实现（`question_hash.dart` ↔ `core/index.mjs`）；
//   · R2 之后本地才是数据源，所以「服务端入库 → 再同步回本地」是纯浪费。
//     直接写本地，云端下次由写队列补推。
//
// ── 与后端解析规则的一一对应（改一处必须同时改另一处）─────────────────────
//   · 题型白名单 / 中文别名      → server/import/json_import.mjs `KNOWN_TYPES` / `TYPE_ALIASES`
//   · 选项三种形状               → `normalizeOptions`
//       `[{key,text}]` / `["A. 文字"]` / `{"A":"文字"}`
//   · 答案数组拼接并大写         → `normalizeAnswer`
//   · 难度中英映射               → `DIFFICULTY_MAP`
//   · 标签分隔符 `[,，、]` 与 10 条上限 → `normalizeTags`
//   · 顶层三种形状               → `pickArray` / `parseQuestionJson`
//       裸数组 / `{questions|items|data|list}` / `.tillroad` 导出体
//   · `needs_review` 的 true / 'true' 双写法 → `flaggedForReview`
//   · 考点路径语义（≤3 层、每层 ≤40 字、只按 `/` 与 `／` 拆）→ resolve_node.mjs
//   · 科目按名匹配（忽略大小写与首尾空白）→ resolve_subject.mjs
//
// ── 刻意**没有**移植的部分（写在这里，免得下次被当成漏做）──────────────────
//   · `splitter.mjs` 的判断题关键词规则（判断/对错/√/×…）：那是「从纯文本切题」的
//     启发式。JSON 导入的题已带结构化字段，用关键词去覆盖用户显式声明的 type 是 bug；
//   · 云端 `remap_tillroad` 的跨设备 id 恢复：本地导入的目标库就是当前库，无需 remap。
//     文件里 `source_subject_id` 只有在文件自带 `subjects` 数组时才会被翻译成科目名。
//
// ── 性能约束（用户要求 111 题 < 5 秒）────────────────────────────────────
//   查重**不做**逐题 `getByHash`：111 题就是 111 次 SQLite 往返。改为一次
//   `SELECT local_id, content_hash FROM questions WHERE user_id=? AND deleted_at IS NULL`
//   把整库 hash 收进内存 Set（千级行 < 10ms），逐题 O(1) 判断。写入是单事务 + 单 Batch。

import 'dart:convert' show jsonDecode, jsonEncode, utf8;
import 'dart:io' show gzip;

import 'package:sqflite/sqflite.dart'
    show Database, DatabaseExecutor, Transaction;

import '../config/api_config.dart';
import '../config/local_config.dart';
import 'dao/dao_base.dart';
import 'dao/question_dao.dart';
import 'dao/table_daos.dart';
import 'local_db.dart';
import 'question_hash.dart';
import 'write_queue.dart' show newLocalId;

import '../logging/app_logger.dart';

// ─────────────────────────────────────────────────────────────────────────────
// 常量
// ─────────────────────────────────────────────────────────────────────────────

/// 科目来源：从文件里每道题自己的 `subject` 字段读（默认）。
const String kImportSubjectModeFromFile = 'from_file';

/// 科目来源：全文件统一用用户在页面上选的科目。
const String kImportSubjectModeUniform = 'uniform';

/// 查重命中时跳过（默认）。
const String kImportDuplicateSkip = 'skip';

/// 查重命中时用文件里的内容覆盖本地已有行。
const String kImportDuplicateOverwrite = 'overwrite';

/// 科目匹配不到时的兜底科目名。
const String kImportFallbackSubjectName = '未分类';

/// 完全没有 exam_profile 时兜底创建的档案名。
const String kImportFallbackProfileLabel = '未命名目标';

/// 写入阶段每多少题回调一次进度（50 条 ≈ 一次 Batch 的一半，进度条不会卡）。
const int kImportProgressStride = 50;

/// `.tillroad` 2.0 新增的 7 张表的顶层键。行里的 id / 外键都是 wire id
/// （= 源设备的 `server_id ?? local_id`），导入时统一翻译到本库新 local_id。
const List<String> _kTillroadExtraTableKeys = <String>[
  'exam_profiles',
  'practice_sessions',
  'attempts',
  'defect_tickets',
  'actions',
  'verifications',
  'review_cycles',
];

/// 与 `server/import/json_import.mjs` 的 `KNOWN_TYPES` 完全一致。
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

/// 后端 `normalizeType` 的中文别名表。
const Map<String, String> _kTypeAliases = <String, String>{
  '单选': 'choice',
  '单选题': 'choice',
  '选择': 'choice',
  '选择题': 'choice',
  '多选': 'multi',
  '多选题': 'multi',
  '判断': 'judge',
  '判断题': 'judge',
  '填空': 'fill',
  '填空题': 'fill',
  '计算': 'calculation',
  '计算题': 'calculation',
  '简答': 'short_answer',
  '简答题': 'short_answer',
  '论述': 'essay',
  '论述题': 'essay',
  '材料': 'material',
  '材料题': 'material',
  '主观': 'subjective',
  '主观题': 'subjective',
};

/// 后端 `DIFFICULTY_MAP`。
const Map<String, String> _kDifficultyMap = <String, String>{
  'easy': 'easy',
  '简单': 'easy',
  '容易': 'easy',
  '易': 'easy',
  'medium': 'medium',
  '中等': 'medium',
  '中': 'medium',
  '一般': 'medium',
  'hard': 'hard',
  '困难': 'hard',
  '难': 'hard',
};

/// 主观题（不需要选项、答案由自评）的题型集合。
const Set<String> _kSubjectiveTypes = <String>{
  'fill',
  'calculation',
  'short_answer',
  'subjective',
  'essay',
};

/// 考点路径的最大层数（对齐 resolve_node.mjs 的 `MAX_DEPTH`）。
const int _kMaxNodeDepth = 3;

/// 单层考点标题的最大字数（对齐 `MAX_TITLE_LENGTH`，按 code point 计）。
const int _kMaxNodeTitleLength = 40;

// ─────────────────────────────────────────────────────────────────────────────
// 进度 / 结果类型（barrel `lib/local/local.dart:108` 已写死这 6 个名字，不可改）
// ─────────────────────────────────────────────────────────────────────────────

/// 本地导入的四个阶段。页面进度条直接按这个枚举出文案。
enum ImportLocalPhase {
  /// 解压 / 解码 / `jsonDecode` / 逐题归一化。
  parsing,

  /// 建本地 hash 集合，逐题判重（含文件内判重）。
  deduping,

  /// 单事务写入（科目、考点、题目）。
  writing,

  /// 完成（含「全部重复」这种 0 新增的正常收尾）。
  done,
}

/// 一次进度回调。`total == 0` 表示该阶段还不知道总数。
class ImportLocalProgress {
  const ImportLocalProgress({
    required this.phase,
    this.current = 0,
    this.total = 0,
  });

  final ImportLocalPhase phase;
  final int current;
  final int total;

  /// 0..1；`total == 0` 时为 null（页面显示不确定进度条）。
  double? get fraction {
    if (total <= 0) return null;
    final double ratio = current / total;
    return ratio < 0 ? 0 : (ratio > 1 ? 1 : ratio);
  }

  /// 页面文案。写在这里而不是页面里，是因为四个阶段的措辞要跟阶段定义同步演进。
  String get label {
    switch (phase) {
      case ImportLocalPhase.parsing:
        return '正在解析文件…';
      case ImportLocalPhase.deduping:
        return total > 0 ? '正在查重（$current/$total）…' : '正在查重…';
      case ImportLocalPhase.writing:
        return total > 0 ? '正在写入本地题库（$current/$total）…' : '正在写入本地题库…';
      case ImportLocalPhase.done:
        return '导入完成';
    }
  }

  @override
  String toString() => 'ImportLocalProgress(${phase.name}, $current/$total)';
}

/// 一条「判重命中」的明细。结果页用它渲染「重复 M 道」的展开列表。
class ImportLocalDuplicate {
  const ImportLocalDuplicate({
    required this.localId,
    required this.stemPreview,
    this.type = '',
    this.contentHash = '',
    this.existingStem,
    this.inFile = false,
  });

  /// 命中的那条题：本地已有行 → 它的 `local_id`；文件内重复 → 同一文件里
  /// 先出现的那道题的 `content_hash`（此时 `localId` 是空串，因为还没写库）。
  final String localId;

  /// 本次文件里这道题的题干（已截断，够展示即可）。
  final String stemPreview;

  /// 归一化后的题型（`choice` / `multi` / …），结果页用来区分「重复的是哪种题」。
  final String type;

  /// 命中的 `content_hash`（64 位 hex）。同一 hash 就是「内容完全相同」。
  final String contentHash;

  /// 本地已有行的题干（仅 `inFile == false` 时有值，用于确认「确实是我库里那道题」）。
  final String? existingStem;

  /// true = 同一次导入内两题撞车；false = 与本地题库已有行撞车。
  final bool inFile;

  /// 命中原因，直接当 UI 文案用。
  String get reason => inFile ? '文件内重复' : '题库已有';

  /// 前 30 个 code point + '…'（按 runes 截，避免劈开代理对）。
  String get shortStem {
    if (stemPreview.runes.length <= 30) return stemPreview;
    return '${String.fromCharCodes(stemPreview.runes.take(30))}…';
  }

  @override
  String toString() => 'ImportLocalDuplicate($shortStem, $reason)';
}

/// 一个科目名在本次导入里落到了哪里。
class ImportLocalSubjectMatch {
  const ImportLocalSubjectMatch({
    this.subjectId,
    this.name = '',
    this.matched = false,
    this.created = false,
    this.uniform = false,
    this.selectedFallback = false,
    this.fallback = false,
    this.missing = false,
  });

  /// 落到的本地 `subjects.local_id`。null = 这道题没有科目（且无法兜底）。
  final String? subjectId;

  /// 文件里写的科目名（uniform 模式下是空串）。
  final String name;

  /// 命中了本地已有科目。
  final bool matched;

  /// 本次导入**新建**了科目（兜底的「未分类」）。
  final bool created;

  /// 来自用户「统一指定」而不是文件。
  final bool uniform;

  /// m59429 批次2：文件里没写科目名（或写的名字在本地对不上），
  /// 落到了用户在界面上显式选的「兜底科目」。
  final bool selectedFallback;

  /// 是兜底的「未分类」。
  final bool fallback;

  /// 既没匹配到、也没兜底成功（无 exam_profile 且无法创建）→ 题目的 subject_id 为 null。
  final bool missing;

  /// 结果页一句话描述。
  String get describe {
    if (uniform) return '统一指定为所选科目';
    if (selectedFallback) return '兜底到所选科目：$name';
    if (created) return '「$name」→ 新建科目（$name）';
    if (missing) return '「$name」未匹配到本地科目';
    return '「$name」→ 已有科目';
  }

  @override
  String toString() =>
      'ImportLocalSubjectMatch($name, id=$subjectId, matched=$matched, '
      'created=$created, missing=$missing)';
}

/// 科目分布统计（结果页「科目匹配」区块）。
class ImportLocalSubjectCount {
  const ImportLocalSubjectCount({
    this.subjectId,
    required this.name,
    this.count = 0,
    this.created = false,
  });

  final String? subjectId;
  final String name;
  final int count;

  /// 这个科目是本次新建的。
  final bool created;

  @override
  String toString() => 'ImportLocalSubjectCount($name, $count)';
}

/// 把一次导入的科目分布压缩成日志用的「短 subject_id → 题数」映射。
///
/// 供导出日志核对「导入时写的 subject_id」与「练习抽题时过滤的 subject_id」
/// 是否同一口径（任务 m52673/F）。id 只留前 8 位，避免日志脱敏把整条打码。
///
/// 任务 P0.3：`subjectId` 为 null / 空的桶必须原样落成 `'null':n` ——以前这里
/// 直接 `continue`，null 桶从日志里消失，导出日志看着「分布完美」，实际练习页
/// 按科目筛题时这 n 道题永远抽不到。'null' 桶不截断、不参与短 id 归并，与
/// 值类统计（server/export_diag.mjs）同一口径。
///
/// 抽成顶层纯函数，使 test/local_import_test.dart 能直接喂构造好的
/// [ImportLocalSubjectCount] 列表断言边界，不依赖 SQLite / 网络。
Map<String, int> summarizeSubjectIdDistribution(
  Iterable<ImportLocalSubjectCount> tally,
) {
  final Map<String, int> counts = <String, int>{};
  for (final ImportLocalSubjectCount c in tally) {
    final String? sid = c.subjectId;
    final String key = (sid == null || sid.isEmpty)
        ? 'null'
        : (sid.length <= 8 ? sid : sid.substring(0, 8));
    counts[key] = (counts[key] ?? 0) + c.count;
  }
  return counts;
}

/// 导入结果。**不抛异常**：任何失败都收敛成 `error` 字段，UI 只判断非空。
class ImportLocalResult {
  const ImportLocalResult({
    this.added = 0,
    this.duplicated = 0,
    this.overwritten = 0,
    this.failed = 0,
    this.overwriteFailures = const <String>[],
    this.error,
    this.duplicates = const <ImportLocalDuplicate>[],
    this.errors = const <String>[],
    this.subjectMatches = const <ImportLocalSubjectCount>[],
    this.subjectMatch,
    this.nodesCreated = 0,
    this.createdNodePaths = const <String>[],
    this.unmatchedSubjects = const <String>[],
    this.elapsedMs = 0,
    this.warnings = const <String>[],
  });

  /// 真正新插入的行数。
  final int added;

  /// 判重后跳过（`duplicateAction == 'skip'`）的行数。
  final int duplicated;

  /// 判重命中后覆盖（`duplicateAction == 'overwrite'`）的行数。
  final int overwritten;

  /// 解析阶段就丢弃的题数（空题干等）。
  final int failed;

  /// 覆盖分支里 UPDATE 影响行数为 0 的目标 local_id（最多保留
  /// [kImportMaxDuplicateDetails] 条）。这些题既没新增也没覆盖，是真实失败。
  final List<String> overwriteFailures;

  /// 整体失败原因（文件格式错、库不可用…）。非 null 时上面几个计数都不可信。
  final String? error;

  /// 判重明细（最多保留 [kImportMaxDuplicateDetails] 条，避免结果页卡死）。
  final List<ImportLocalDuplicate> duplicates;

  /// 逐题失败原因（形如「第 3 题：缺少题干」）。
  final List<String> errors;

  /// 每个科目落到了哪里、各几道题。
  final List<ImportLocalSubjectCount> subjectMatches;

  /// uniform 模式下的单一科目匹配（from_file 时为 null）。
  final ImportLocalSubjectMatch? subjectMatch;

  /// 本次新建的考点数。
  final int nodesCreated;

  /// 新建的考点路径（`资料分析/增长率`）。
  final List<String> createdNodePaths;

  /// 文件里出现、但本地匹配不到且没兜底的科目名。
  final List<String> unmatchedSubjects;

  /// 整个导入耗时（毫秒），用于验证「111 题 < 5 秒」。
  final int elapsedMs;

  /// 非致命告警：`.tillroad` 附加表逐张恢复失败时收集于此。
  ///
  /// 题目导入主结果（added/duplicated/...）与 [isSuccess] 不受影响，
  /// 结果页据此显示「部分历史恢复失败」提示，让用户知道备份没完整还原。
  final List<String> warnings;

  /// 至少有题落库。
  bool get isSuccess => added > 0 || overwritten > 0;

  /// 全部重复、一条没写进去（这是正常收尾，不是错误）。
  bool get allSkipped => added == 0 && overwritten == 0 && duplicated > 0;

  // ── 兼容别名：页面/报告里可能用另一套命名，两套都成立 ──
  int get newCount => added;
  int get duplicateCount => duplicated;
  int get overwrittenCount => overwritten;

  /// 文件里一共多少道题（成功 + 重复 + 失败）。
  int get total => added + duplicated + overwritten + failed;

  @override
  String toString() =>
      'ImportLocalResult(added=$added, dup=$duplicated, overwrite=$overwritten, '
      'failed=$failed, nodes=$nodesCreated, warnings=${warnings.length}, error=$error)';
}

/// 结果页最多列出的重复明细条数。
const int kImportMaxDuplicateDetails = 20;

/// 预览结果（`previewImportLocally`）。与 [ImportLocalResult] 分开，是因为预览
/// **不写库**，不该带着 `added/overwritten` 这种会误导调用方的字段。
class ImportLocalPreview {
  const ImportLocalPreview({
    this.total = 0,
    this.newCount = 0,
    this.duplicateCount = 0,
    this.duplicates = const <ImportLocalDuplicate>[],
    this.parseErrors = const <String>[],
    this.subjectCounts = const <ImportLocalSubjectCount>[],
    this.unmatchedSubjects = const <String>[],
    this.error,
  });

  /// 解析出来的题数。
  final int total;

  /// 其中会新增的。
  final int newCount;

  /// 其中会判定为重复的。
  final int duplicateCount;

  final List<ImportLocalDuplicate> duplicates;
  final List<String> parseErrors;
  final List<ImportLocalSubjectCount> subjectCounts;
  final List<String> unmatchedSubjects;
  final String? error;

  /// 等价于云端的 `ImportPreviewResult.isEmptyFile`。
  bool get isEmptyFile => newCount == 0 && duplicateCount == 0;
}

// ─────────────────────────────────────────────────────────────────────────────
// 解析（纯函数，无 IO）
// ─────────────────────────────────────────────────────────────────────────────

/// 阶段5：从归一化后的一题里提取判分规格 answer_spec。
///
/// `answer_spec` 可能是 Map，也可能是 JSON 字符串；文件也可能把
/// `answer_mode` / `blanks` / `blanks_unordered` / `rubric` / `review_status`
/// 平铺在题顶层（camelCase 已经被 [_normalizeQuestionKeys] 归一）。
/// 返回空 Map 表示这道题没带规格。
Map<String, Object?> _parseAnswerSpec(Map<Object?, Object?> question) {
  final Map<String, Object?> spec = <String, Object?>{};

  void copySpec(Map<Object?, Object?> raw) {
    raw.forEach((Object? k, Object? v) {
      if (k is String) spec[_snakeizeJsonKey(k)] = v;
    });
  }

  final Object? raw = question['answer_spec'];
  if (raw is String) {
    if (raw.trim().isNotEmpty) {
      try {
        final Object? decoded = jsonDecode(raw);
        if (decoded is Map) copySpec(decoded);
      } on FormatException {
        // 规格 JSON 非法时按「没带」处理，不阻断整题导入。
      }
    }
  } else if (raw is Map) {
    copySpec(raw);
  }

  // 顶层平铺字段补齐 block 里没有的键。
  for (final String key in const <String>[
    'answer_mode',
    'blanks',
    'blanks_unordered',
    'rubric',
    'review_status',
  ]) {
    final Object? v = question[key];
    if (v != null && !spec.containsKey(key)) spec[key] = v;
  }
  return spec;
}

/// 解析后的一道题（还没算 hash、还没落库）。
class _ParsedQuestion {
  _ParsedQuestion({
    required this.type,
    required this.stem,
    required this.options,
    required this.tags,
    required this.isSubjective,
    required this.generationMeta,
    this.answerSpec = const <String, Object?>{},
    this.answer,
    this.analysis,
    this.formulaText,
    this.difficulty,
    this.subjectName,
    this.nodePath = const <String>[],
    this.wireId = '',
  });

  final String type;
  final String stem;
  final List<LocalQuestionOption> options;
  final List<String> tags;
  final bool isSubjective;
  final Map<String, Object?> generationMeta;

  /// 判分规格（questions.answer_spec）。空 Map = 文件没带规格，写库时存 NULL。
  final Map<String, Object?> answerSpec;
  final String? answer;
  final String? analysis;
  final String? formulaText;
  final String? difficulty;

  /// 文件里这道题的科目名（uniform 模式下不使用）。
  final String? subjectName;

  /// 文件里这道题的考点路径（已拆层、已截断）。空 = 这道题没考点。
  final List<String> nodePath;

  /// 文件里这道题的 wire id（`server_id ?? local_id`）。完整迁移时按
  /// content_hash 回填的本库 local_id 建立映射，供 attempts / defect_tickets
  /// 把 question_id 从 wire id 翻译成本库 local_id。
  final String wireId;

  /// 判重用的内容 hash，查重阶段回填。
  ///
  /// 不在构造函数里算：`questionContentHash` 要等 options 归一化成
  /// `[{key,text}]` 之后才算得准；也不放进 `final`，因为它属于解析之后
  /// 的「查重」阶段，与纯解析职责分开。
  String? contentHash;

  /// `duplicateAction == 'overwrite'` 且命中本地已有行时，被覆盖那一行的 `local_id`。
  String? overwriteTargetId;
}

/// 一次解析的产物。
class _ParsedFile {
  _ParsedFile({
    required this.questions,
    required this.errors,
    this.extraTables = const <String, List<Map<String, Object?>>>{},
    this.directoryTables = const <String, List<Map<String, Object?>>>{},
  });

  final List<_ParsedQuestion> questions;

  /// 逐题失败原因（「第 3 题：缺少题干」这种）。
  final List<String> errors;

  /// `.tillroad` 2.0 顶层新增的 7 张表的原始行（wire id 原样保留，不翻译）。
  /// version '1.0' 文件没有这些键 → 空 Map，恢复函数直接 no-op。
  final Map<String, List<Map<String, Object?>>> extraTables;

  /// `.tillroad` 的 subjects / knowledge_nodes 原始行（wire id 原样保留）。
  /// 供 A6 在题目写入前先落目录表、建立 wire→local 恒等映射。
  /// 普通 JSON 与 v1.0（无此语义）时为空。
  final Map<String, List<Map<String, Object?>>> directoryTables;
}

/// 解压 + 解码 + `jsonDecode` + 逐题归一化。失败抛 [FormatException]。
///
/// `bytes` 是文件原始字节：`.tillroad` 是 **gzip 压缩过的 JSON**（见
/// `server/import/extract.mjs` 的白名单），所以先 gunzip 再按 UTF-8 解。
/// `dart:io` 自带 `gzip`，不需要引 `archive` 之类的第三方包。
_ParsedFile _parseBytes(List<int> bytes, String filename) {
  final String lower = filename.toLowerCase();
  final bool isTillroad = lower.endsWith('.tillroad');

  List<int> raw = bytes;
  if (isTillroad) {
    try {
      raw = gzip.decode(bytes);
    } catch (e) {
      throw const FormatException('.tillroad 解压失败（文件可能已损坏）');
    }
  }

  String text;
  try {
    text = utf8.decode(raw);
  } on FormatException {
    throw const FormatException('文件不是合法的 UTF-8 文本');
  }
  // Windows 记事本存下来的 UTF-8 常带 BOM，`jsonDecode` 见到 \uFEFF 会直接报错。
  if (text.isNotEmpty && text.codeUnitAt(0) == 0xFEFF) {
    text = text.substring(1);
  }

  Object? data;
  try {
    data = jsonDecode(text);
  } on FormatException catch (e) {
    throw FormatException('JSON 解析失败：${e.message}');
  }

  // ── 顶层形状 ──
  // 裸数组 [...]，或对象 {}。对象里按后端 `pickArray` 的键序找第一个数组。
  List<Object?> questionItems;
  if (data is List) {
    questionItems = data;
  } else if (data is Map) {
    questionItems = _pickArray(data, const <String>[
      'questions',
      'items',
      'data',
      'list',
    ]);
  } else {
    throw const FormatException('JSON 顶层既不是数组，也没有 questions 数组');
  }
  if (questionItems.isEmpty && data is Map) {
    // 空对象 {} 也会走到这里：没有 questions 键就是格式不对。
    throw const FormatException('JSON 顶层既不是数组，也没有 questions 数组');
  }

  // `.tillroad` 导出体会自带 subjects / knowledgeNodes，用它们把
  // `source_subject_id` 翻译成科目名（普通 AI JSON 没有这段，忽略即可）。
  final Map<String, String> subjectIdToName = <String, String>{};
  final Map<String, List<String>> nodeIdToPath = <String, List<String>>{};
  final Map<String, List<Map<String, Object?>>> directoryTables =
      <String, List<Map<String, Object?>>>{};
  if (data is Map) {
    for (final Object? s in _pickArray(data, const <String>['subjects'])) {
      if (s is! Map) continue;
      // A6：原样收集科目行，供题目写入前恢复目录表（wire id 恒等映射）。
      directoryTables
          .putIfAbsent('subjects', () => <Map<String, Object?>>[])
          .add(<String, Object?>{
            for (final MapEntry<Object?, Object?> entry in s.entries)
              '${entry.key}': entry.value,
          });
      final String id = _field(s, 'id', 'local_id');
      final String name = _trim(s['name'] ?? s['title']);
      if (id.isNotEmpty && name.isNotEmpty) subjectIdToName[id] = name;
    }
    for (final Object? n in _pickArray(data, const <String>[
      'knowledge_nodes',
      'knowledgeNodes',
    ])) {
      if (n is! Map) continue;
      // A6：原样收集考点行，供题目写入前恢复目录表。
      directoryTables
          .putIfAbsent('knowledge_nodes', () => <Map<String, Object?>>[])
          .add(<String, Object?>{
            for (final MapEntry<Object?, Object?> entry in n.entries)
              '${entry.key}': entry.value,
          });
      final String id = _field(n, 'id', 'local_id');
      final List<String> path = _nodePathOf(n);
      if (id.isNotEmpty && path.isNotEmpty) nodeIdToPath[id] = path;
    }
  }

  // `.tillroad` 2.0 会多带 7 张表的原始行。这里只做「原样收集」：行内 id 与
  // 外键保持 wire id，真正的翻译在 restoreTillroadTables 的写事务里完成。
  // version '1.0' 文件没有这些键 → extraTables 为空。
  final Map<String, List<Map<String, Object?>>> extraTables =
      <String, List<Map<String, Object?>>>{};
  if (data is Map) {
    for (final String key in _kTillroadExtraTableKeys) {
      final List<Map<String, Object?>> rows = <Map<String, Object?>>[];
      for (final Object? item in _pickArray(data, <String>[key])) {
        if (item is! Map) continue;
        rows.add(<String, Object?>{
          for (final MapEntry<Object?, Object?> entry in item.entries)
            '${entry.key}': entry.value,
        });
      }
      if (rows.isNotEmpty) extraTables[key] = rows;
    }
  }

  final List<_ParsedQuestion> questions = <_ParsedQuestion>[];
  final List<String> errors = <String>[];
  int index = 0;
  for (final Object? item in questionItems) {
    index++;
    if (item is! Map) {
      errors.add('第 $index 题：这一项不是对象');
      continue;
    }
    // 任务 P0.2：同一字段常以 snake_case 与 camelCase 两种拼写混在同一份文件里
    // （不同 AI 生成批次拼接）。jsonDecode 出来的 Map 键是精确匹配，逐字段双写
    // 既啰嗦又漏得快；先把每题的键整体归一化成 snake_case，后面只写一种。
    // 原有的 snake/camel 双写（_field）保持兼容——camelCase 键归一化后正是
    // 对应的 snake_case；键名两侧的空白（手写 JSON）也在这里剥掉。
    final Map<Object?, Object?> question = _normalizeQuestionKeys(item);
    final String stem = _trim(
      question['stem'] ?? question['question'] ?? question['title'],
    );
    if (stem.isEmpty) {
      errors.add('第 $index 题：缺少题干');
      continue;
    }

    final List<LocalQuestionOption> options = _normalizeOptions(
      question['options'] ?? question['choices'],
    );
    final String? answer = _normalizeAnswer(
      question['answer'] ?? question['correct_answer'],
    );
    final String? analysis = _nullable(
      _trim(
        question['analysis'] ?? question['explain'] ?? question['explanation'],
      ),
    );
    final String? formulaText = _nullable(
      _field(question, 'formula_text', 'formulaText'),
    );
    final String? reviewNote = _nullable(
      _field(question, 'review_note', 'reviewNote'),
    );
    final String? difficulty = _normalizeDifficulty(question['difficulty']);
    final List<String> tags = _normalizeTags(question['tags']);

    // 文件里显式声明了 type 就用它（与后端一致：declared 优先，不再启发式覆盖）。
    final String? declared = _normalizeType(question['type']);
    final bool flagged = _isTrueish(
      _field(question, 'needs_review', 'needsReview'),
    );
    final ({String type, bool needsReview, String confidence, String source})
    detected = _detectType(
      declared: declared,
      options: options,
      answer: answer,
    );

    // 科目：优先 `subject` 文本；否则把 `source_subject_id` 用文件自带 subjects 表翻译。
    String subjectName = _trim(question['subject']);
    if (subjectName.isEmpty) {
      final String srcId = _field(
        question,
        'source_subject_id',
        'sourceSubjectId',
      );
      final String? mapped = subjectIdToName[srcId];
      if (mapped != null) subjectName = mapped;
    }
    if (subjectName.isEmpty && isTillroad) {
      // A6：`.tillroad` 导出体用 `subject_id` 存 wire id（不是 source_subject_id），
      // 按文件自带 subjects 表名翻译，让题目命中 A6 恢复的目录行而非新建「未分类」。
      final String? mapped = subjectIdToName[_trim(question['subject_id'])];
      if (mapped != null) subjectName = mapped;
    }

    // 考点：`node` 可能是标题字符串，也可能是 {title, path:[...]}，也可能是
    // `source_knowledge_node_id`（文件自带 knowledgeNodes 时按 id 翻译）。
    List<String> nodePath = const <String>[];
    final Object? rawNode =
        question['node'] ??
        question['knowledge_node'] ??
        question['knowledgeNode'];
    if (rawNode != null) {
      nodePath = rawNode is Map
          ? _nodePathOf(rawNode)
          : _splitNodePath(_trim(rawNode));
    }
    if (nodePath.isEmpty) {
      final String srcNodeId = _field(
        question,
        'source_knowledge_node_id',
        'sourceKnowledgeNodeId',
      );
      final List<String>? mapped = nodeIdToPath[srcNodeId];
      if (mapped != null) nodePath = mapped;
    }
    if (nodePath.isEmpty && isTillroad) {
      // A6：`.tillroad` 导出体用 `knowledge_node_id` 存 wire id。
      final List<String>? mapped =
          nodeIdToPath[_trim(question['knowledge_node_id'])];
      if (mapped != null) nodePath = mapped;
    }

    final Map<String, Object?> meta = <String, Object?>{
      'import_format': isTillroad ? 'tillroad' : 'json',
      'detected_type': detected.type,
      'type_source': detected.source,
      'type_confidence': detected.confidence,
      'needs_review': detected.needsReview || flagged,
    };
    if (reviewNote != null) meta['review_note'] = reviewNote;
    if (flagged) meta['flagged_for_review'] = true;
    if (declared != null) meta['declared_type'] = declared;
    final Map<String, Object?> answerSpec = _parseAnswerSpec(question);

    questions.add(
      _ParsedQuestion(
        type: detected.type,
        stem: stem,
        options: options,
        tags: tags,
        isSubjective: _kSubjectiveTypes.contains(detected.type),
        generationMeta: meta,
        answerSpec: answerSpec,
        answer: answer,
        analysis: analysis,
        formulaText: formulaText,
        difficulty: difficulty,
        subjectName: _nullable(subjectName),
        nodePath: nodePath,
        wireId: _wireIdOf(question),
      ),
    );
  }

  return _ParsedFile(
    questions: questions,
    errors: errors,
    extraTables: extraTables,
    directoryTables: directoryTables,
  );
}

/// 文件里一行的 wire id：导出端写 `id = server_id ?? local_id`；兼容
/// 直接写 server_id / local_id 的手工文件。
String _wireIdOf(Map<Object?, Object?> row) {
  final String id = _trim(row['id']);
  if (id.isNotEmpty) return id;
  final String serverId = _trim(row['server_id']);
  if (serverId.isNotEmpty) return serverId;
  return _trim(row['local_id']);
}

/// 后端 `pickArray`：先看 `data` 自己，再看 `data.data`（有些模型会多包一层）。
List<Object?> _pickArray(Map<Object?, Object?> data, List<String> keys) {
  final List<Map<Object?, Object?>> scopes = <Map<Object?, Object?>>[data];
  final Object? nested = data['data'];
  if (nested is Map) scopes.add(nested);
  for (final Map<Object?, Object?> scope in scopes) {
    for (final String key in keys) {
      final Object? value = scope[key];
      if (value is List) return value;
    }
  }
  return const <Object?>[];
}

/// 任务 P0.2：把一题的键名整体归一化成 snake_case。
///
/// 映射规则：驼峰边界（`correctAnswer` → `correct_answer`）、空格 / 连字符 /
/// 点号（`correct answer`、`correct-answer`、`correct.answer` → `correct_answer`）、
/// 键名两侧空白剥掉；snake_case 原样保留。值与出现顺序不动——归一化后撞车时
/// （文件里同时有 `correct_answer` 与 `correctAnswer`）保留先出现的那个，与
/// `??` 链「前者优先」的旧口径一致。非字符串键（理论上不会出现）原样透传。
Map<Object?, Object?> _normalizeQuestionKeys(Map<Object?, Object?> raw) {
  final Map<Object?, Object?> out = <Object?, Object?>{};
  raw.forEach((Object? k, Object? v) {
    if (k is! String) {
      out[k] = v;
      return;
    }
    final String key = _snakeizeJsonKey(k);
    if (!out.containsKey(key)) out[key] = v;
  });
  return out;
}

/// 单个键名 → snake_case：
///   · 驼峰边界：小写/数字后跟大写 → 插下划线（`correctAnswer` → `correct_answer`）；
///   · 连续大写串后接「大写+小写」：边界落在大写串末位前（`URLPath` → `url_path`）；
///   · 空格 / `\t` / 全角空格 / `-` / `.` / `_` → 统一为一个下划线；
///   · 其余字符原样小写。
String _snakeizeJsonKey(String key) {
  final RegExp boundary = RegExp(r'([a-z0-9])([A-Z])|([A-Z]+)([A-Z][a-z])');
  final String s = key.trim().replaceAllMapped(boundary, (Match m) {
    final String head = m.group(1) ?? m.group(3) ?? '';
    final String tail = m.group(2) ?? m.group(4) ?? '';
    return '${head}_$tail';
  });
  final StringBuffer sb = StringBuffer();
  bool lastWasSeparator = true; // 首尾分隔符都要剥掉：按「上一个是分隔符」起步。
  for (final int code in s.codeUnits) {
    final String ch = String.fromCharCode(code);
    final bool isSeparator =
        ch == ' ' ||
        ch == '\t' ||
        ch == '\u3000' ||
        ch == '-' ||
        ch == '.' ||
        ch == '_';
    if (isSeparator) {
      if (!lastWasSeparator) sb.write('_');
      lastWasSeparator = true;
      continue;
    }
    sb.write(ch.toLowerCase());
    lastWasSeparator = false;
  }
  return sb.toString();
}

/// `pickField` 的 Dart 版：蛇形优先，其次驼峰；都没有返回空串。
String _field(Map<Object?, Object?> raw, String snake, String camel) {
  final Object? a = raw[snake];
  if (a != null) return _trim(a);
  return _trim(raw[camel]);
}

String? _nullable(String s) => s.isEmpty ? null : s;

String _trim(Object? v) {
  if (v == null) return '';
  if (v is String) return v.trim();
  return v.toString().trim();
}

bool _isTrueish(Object? v) {
  if (v == null) return false;
  if (v is bool) return v;
  if (v is num) return v != 0;
  return v.toString().toLowerCase() == 'true';
}

/// 后端 `normalizeType`：小写 + 白名单 + 中文别名。
String? _normalizeType(Object? raw) {
  final String s = _trim(raw).toLowerCase();
  if (s.isEmpty) return null;
  if (_kKnownTypes.contains(s)) return s;
  return _kTypeAliases[s];
}

String _letterOf(int i) => String.fromCharCode(65 + (i % 26));

/// 后端 `normalizeOptions` 的三种输入形状。
List<LocalQuestionOption> _normalizeOptions(Object? raw) {
  if (raw == null) return const <LocalQuestionOption>[];
  final List<LocalQuestionOption> out = <LocalQuestionOption>[];
  final RegExp prefixed = RegExp(r'^([A-Za-z])[\s.、,，:：)）]\s*(.*)$');

  if (raw is List) {
    for (final Object? item in raw) {
      if (item is Map) {
        final String key = _trim(item['key'] ?? item['label']);
        final String text = _trim(
          item['text'] ?? item['content'] ?? item['value'],
        );
        if (text.isEmpty) continue;
        out.add(
          LocalQuestionOption(
            key: key.isEmpty ? _letterOf(out.length) : key.toUpperCase(),
            text: text,
          ),
        );
      } else {
        final String line = _trim(item);
        if (line.isEmpty) continue;
        final RegExpMatch? m = prefixed.firstMatch(line);
        if (m != null) {
          out.add(
            LocalQuestionOption(
              key: m.group(1)!.toUpperCase(),
              text: (m.group(2) ?? '').trim(),
            ),
          );
        } else {
          out.add(LocalQuestionOption(key: _letterOf(out.length), text: line));
        }
      }
    }
    return out;
  }

  if (raw is Map) {
    // 字典形状 `{"A": "文字"}`：Map 的键序遍历，不排序——与后端 `Object.entries` 一致。
    raw.forEach((Object? k, Object? v) {
      final String text = _trim(v);
      if (text.isEmpty) return;
      out.add(LocalQuestionOption(key: _trim(k).toUpperCase(), text: text));
    });
    return out;
  }
  return const <LocalQuestionOption>[];
}

/// 后端 `normalizeAnswer`：数组 → 大写拼接；标量 → trim。
String? _normalizeAnswer(Object? raw) {
  if (raw == null) return null;
  if (raw is List) {
    final String joined = raw
        .map((Object? v) => _trim(v).toUpperCase())
        .where((String s) => s.isNotEmpty)
        .join();
    return joined.isEmpty ? null : joined;
  }
  final String s = _trim(raw);
  return s.isEmpty ? null : s;
}

String? _normalizeDifficulty(Object? raw) {
  final String s = _trim(raw).toLowerCase();
  if (s.isEmpty) return null;
  return _kDifficultyMap[s];
}

/// 后端 `normalizeTags`：数组或按 `[,，、]` 拆，去空、去重、上限 10。
List<String> _normalizeTags(Object? raw) {
  if (raw == null) return const <String>[];
  final Iterable<String> source = raw is List
      ? raw.map(_trim)
      : _trim(raw).split(RegExp('[,，、]'));
  final List<String> out = <String>[];
  final Set<String> seen = <String>{};
  for (final String raw in source) {
    final String tag = raw.trim();
    if (tag.isEmpty) continue;
    if (!seen.add(tag)) continue;
    out.add(tag);
    if (out.length >= 10) break;
  }
  return out;
}

/// 题型判定。声明优先；没声明才推断。
///
/// 推断规则是 `server/import/splitter.mjs` `detectQuestionType` 的**最小子集**：
/// 有选项就看答案里有几个不同字母（≥2 → multi，否则 choice）；没选项就是 fill。
/// 与任务书写的「answer 长度 > 1 → multi」略有出入（这里按**字母个数**判）：
/// 因为答案可能是「正确」这种两个字的中文，按长度判会把它误判成多选。
({String type, bool needsReview, String confidence, String source})
_detectType({
  required String? declared,
  required List<LocalQuestionOption> options,
  required String? answer,
}) {
  if (declared != null) {
    return (
      type: declared,
      needsReview: false,
      confidence: 'high',
      source: 'declared',
    );
  }
  final bool hasAnswer = (answer ?? '').isNotEmpty;
  if (options.length >= 2) {
    final Set<String> letters = <String>{};
    for (final int unit in (answer ?? '').codeUnits) {
      final int c = unit;
      final bool isUpper = c >= 0x41 && c <= 0x5A;
      final bool isLower = c >= 0x61 && c <= 0x7A;
      if (isUpper || isLower) letters.add(String.fromCharCode(c).toUpperCase());
    }
    if (letters.length >= 2) {
      return (
        type: 'multi',
        needsReview: false,
        confidence: hasAnswer ? 'high' : 'medium',
        source: 'inferred',
      );
    }
    // 有选项但没答案、或答案不是选项字母 → 结构上仍是选择题，但要人工确认单选/多选。
    return (
      type: 'choice',
      needsReview: !hasAnswer || letters.isEmpty,
      confidence: 'medium',
      source: 'inferred',
    );
  }
  return (
    type: 'fill',
    needsReview: false,
    confidence: hasAnswer ? 'high' : 'medium',
    source: 'inferred',
  );
}

/// 后端 `splitNodePath`：按 `/` 与 `／` 拆，整段 trim，丢空段，最多 3 层，
/// 每层按 **code point** 截到 40 字（不是 UTF-16 code unit，避免劈开代理对）。
List<String> _splitNodePath(String raw) {
  if (raw.isEmpty) return const <String>[];
  final List<String> out = <String>[];
  for (final String segment in raw.split(RegExp('[/／]'))) {
    final String title = _clipNodeTitle(segment);
    if (title.isEmpty) continue;
    out.add(title);
    if (out.length >= _kMaxNodeDepth) break;
  }
  return out;
}

/// `node` 是对象时的路径：优先 `path` 数组，其次 `title` / `name`。
List<String> _nodePathOf(Map<Object?, Object?> node) {
  final Object? path = node['path'];
  if (path is List) {
    final List<String> out = <String>[];
    for (final Object? seg in path) {
      final String title = _clipNodeTitle(_trim(seg));
      if (title.isEmpty) continue;
      out.add(title);
      if (out.length >= _kMaxNodeDepth) break;
    }
    if (out.isNotEmpty) return out;
  }
  return _splitNodePath(_trim(node['title'] ?? node['name']));
}

String _clipNodeTitle(String raw) {
  // `\s+` 折叠成一个空格（与后端 `replace(/\s+/g,' ')` 一致）。
  final String collapsed = raw.replaceAll(RegExp(r'\s+'), ' ').trim();
  if (collapsed.isEmpty) return '';
  final Runes runes = collapsed.runes;
  if (runes.length <= _kMaxNodeTitleLength) return collapsed;
  return String.fromCharCodes(runes.take(_kMaxNodeTitleLength));
}

// ─────────────────────────────────────────────────────────────────────────────
// 本地库读写
// ─────────────────────────────────────────────────────────────────────────────

/// 科目名归一（匹配口径）：trim + 折叠内部空白 + 小写。
///
/// 比后端 `resolve_subject.mjs` 多了「内部连续空白折叠」这一条：中文文件名里
/// 全角空格 / 制表符很常见，`,` 匹配不上会让整批题掉进「未分类」。
String _normalizeSubjectKey(Object? name) {
  final String s = _trim(name);
  if (s.isEmpty) return '';
  return s.replaceAll(RegExp(r'\s+'), ' ').toLowerCase();
}

/// 一次 `SELECT` 把该用户所有科目捞出来。
///
/// `subjects` 表**没有 user_id 列**（它是 exam_profile 的下级目录表），
/// 所以必须 JOIN 到 `exam_profiles` 才能限定用户。
Future<List<Map<String, Object?>>> _listUserSubjects(
  DatabaseExecutor db,
  String userId,
) {
  return db.rawQuery(
    'SELECT s.local_id AS local_id, s.name AS name '
    'FROM subjects s JOIN exam_profiles p ON p.local_id = s.exam_profile_id '
    'WHERE p.user_id = ? ORDER BY s.created_at ASC',
    <Object?>[userId],
  );
}

/// 文件名匹配本地科目的三档（与云端 `server/import/resolve_subject.mjs` 一致）。
enum _SubjectMatchTier { exact, contains, contained }

class _SubjectTierHit {
  const _SubjectTierHit(this.tier, this.row);
  final _SubjectMatchTier tier;
  final Map<String, Object?> row;
}

/// 三档匹配（exact > contains > contained），同档取本地科目名最短者。
///
/// `fileKey` 是文件里科目名的归一值（非空）。
_SubjectTierHit? _findFuzzySubjectRow(
  List<Map<String, Object?>> rows,
  String fileKey,
) {
  if (fileKey.isEmpty) return null;
  _SubjectTierHit? best;
  for (final Map<String, Object?> row in rows) {
    final String rowKey = _normalizeSubjectKey(row['name']);
    if (rowKey.isEmpty) continue;
    final _SubjectMatchTier tier;
    if (rowKey == fileKey) {
      tier = _SubjectMatchTier.exact;
    } else if (rowKey.contains(fileKey)) {
      tier = _SubjectMatchTier.contains;
    } else if (fileKey.contains(rowKey)) {
      tier = _SubjectMatchTier.contained;
    } else {
      continue;
    }
    if (best == null || tier.index < best.tier.index) {
      best = _SubjectTierHit(tier, row);
    } else if (tier.index == best.tier.index) {
      final String bestName = _normalizeSubjectKey(best.row['name']);
      if (rowKey.length < bestName.length) {
        best = _SubjectTierHit(tier, row);
      }
    }
  }
  return best;
}

/// 把界面传来的「所选科目 id」解析成 [ImportLocalSubjectMatch]。
///
/// 界面下拉给的是 `loadPracticeSubjects` 返回的 wire id（`server_id ?? local_id`），
/// 而本地新建科目的 local_id 是随机串；本地导入行的 `questions.subject_id` 写的是
/// `subjects.local_id` → 必须先按 server_id 或 local_id 解析成 local_id。
/// 没选 / 选了库里不存在的 id → 返回 null（调用方走原有逻辑）。
Future<ImportLocalSubjectMatch?> _resolveSelectedSubjectHit(
  DatabaseExecutor db,
  String userId,
  String? selectedSubjectId,
) async {
  if (selectedSubjectId == null || selectedSubjectId.isEmpty) return null;
  final List<Map<String, Object?>> rows = await db.rawQuery(
    'SELECT s.local_id AS local_id, s.name AS name '
    'FROM subjects s JOIN exam_profiles p ON p.local_id = s.exam_profile_id '
    'WHERE p.user_id = ? AND (s.server_id = ? OR s.local_id = ?) '
    'LIMIT 1',
    <Object?>[userId, selectedSubjectId, selectedSubjectId],
  );
  if (rows.isEmpty) return null;
  return ImportLocalSubjectMatch(
    subjectId: rows.first['local_id'] as String?,
    name: _trim(rows.first['name']),
    matched: true,
    selectedFallback: true,
  );
}

/// 找该用户的第一份 exam_profile；没有就建一份兜底档案。
///
/// 为什么必须兜底：`subjects.exam_profile_id` 是 NOT NULL，没有档案就连
/// 「未分类」都建不出来，整批题的科目只能为 null。
Future<String?> _ensureExamProfile(DatabaseExecutor db, String userId) async {
  final List<Map<String, Object?>> existing = await db.query(
    'exam_profiles',
    columns: <String>['local_id'],
    where: 'user_id = ?',
    whereArgs: <Object?>[userId],
    orderBy: 'created_at ASC',
    limit: 1,
  );
  if (existing.isNotEmpty) return existing.first['local_id'] as String?;

  final String id = newLocalId();
  final String now = nowIso();
  await LocalDaos.examProfiles.insert(db, <String, Object?>{
    Col.localId: id,
    Col.serverId: null,
    Col.syncState: SyncState.synced,
    Col.userId: userId,
    'target_label': kImportFallbackProfileLabel,
    'status': 'active',
    Col.createdAt: now,
    Col.updatedAt: now,
    Col.version: 1,
  });
  return id;
}

/// 题目/文件级科目匹配（barrel 里写死的公开名）。
///
/// 解析顺序：
///   1. [uniformSubjectId] 非空（用户选了「统一指定」）→ 直接用它，**不看**文件；
///   2. [selectedSubjectId] 非空（界面选了科目，from_file 模式）且文件里名字为空
///      或匹配不到 → 兜底到用户选的那个科目（不建「未分类」）；
///   3. 文件里名字为空且没有 [selectedSubjectId] → [createFallback] 为 true 时
///      用/建「未分类」（m61546：空名也要有非空 subject_id，否则考点建不出来），
///      否则 missing；
///   4. 与本地科目 name 三档匹配（与云端 resolve_subject.mjs 同口径）：
///      exact（归一后相等）> contains（本地名包含文件里的名字）>
///      contained（文件里的名字包含本地名，本地名非空）；同档取名字最短的；
///   5. 都不中 → [createFallback] 为 true 时用/建「未分类」，否则 missing。
///
/// 为什么要有 [selectedSubjectId]：界面上的科目选择器本来就是让用户指定
/// 「这些题归到哪」。旧实现只在 uniform 模式才看它，from_file 模式下 JSON 里的
/// `subject: ""` 或 `subject: "时政"`（界面选的是同一科但库里名字不同）
/// 会落到 null / 未分类 → 题目在练习配置页按科目筛时抽不到。
/// 现在界面所选科目是兜底，文件里能按名精确匹配到别的科目时仍尊重文件。
///
/// [cache] 是给批量导入用的：111 道题通常只有 1~5 个不同科目名，
/// 每次不同名去查一次库即可，同名的直接命中缓存（含刚建出来的「未分类」）。
Future<ImportLocalSubjectMatch> localImportSubjectMatch({
  required DatabaseExecutor db,
  required String userId,
  String? name,
  String? uniformSubjectId,
  bool createFallback = true,
  Map<String, ImportLocalSubjectMatch>? cache,
  String? selectedSubjectId,
}) async {
  if (uniformSubjectId != null && uniformSubjectId.isNotEmpty) {
    AppLogger.instance.info(
      'LOCAL',
      '导入科目「${_trim(name)}」→ 统一指定 $uniformSubjectId',
    );
    return ImportLocalSubjectMatch(
      subjectId: uniformSubjectId,
      name: _trim(name),
      matched: true,
      uniform: true,
    );
  }

  // 界面所选科目（from_file 模式的兜底）：解析一次。
  final ImportLocalSubjectMatch? selectedHit = await _resolveSelectedSubjectHit(
    db,
    userId,
    selectedSubjectId,
  );

  final String key = _normalizeSubjectKey(name);

  final List<Map<String, Object?>> rows = await _listUserSubjects(db, userId);

  // 兜底「未分类」：空名（未选界面科目）与三档都匹配不上的名字都落到这里，
  // 同一批导入只建一次。空名也落「未分类」而不是 missing：没写科目名时题目
  // 仍要有 subject_id，否则考点（knowledge_nodes.subject_id NOT NULL）建不出来。
  Future<ImportLocalSubjectMatch> useFallback() async {
    final String fallbackKey = _normalizeSubjectKey(kImportFallbackSubjectName);
    final ImportLocalSubjectMatch? cachedFallback = cache?[fallbackKey];
    if (cachedFallback != null) {
      cache?[key] = cachedFallback;
      return cachedFallback;
    }
    for (final Map<String, Object?> row in rows) {
      if (_normalizeSubjectKey(row['name']) == fallbackKey) {
        final ImportLocalSubjectMatch hit = ImportLocalSubjectMatch(
          subjectId: row['local_id'] as String?,
          name: kImportFallbackSubjectName,
          matched: true,
          fallback: true,
        );
        cache?[fallbackKey] = hit;
        cache?[key] = hit;
        return hit;
      }
    }

    final String? profileId = await _ensureExamProfile(db, userId);
    if (profileId == null) {
      // 连档案都建不出来（理论上不会发生）→ 退化成 subject_id: null。
      final ImportLocalSubjectMatch miss = ImportLocalSubjectMatch(
        name: _trim(name),
        missing: true,
      );
      cache?[key] = miss;
      return miss;
    }

    final String id = newLocalId();
    final String now = nowIso();
    await LocalDaos.subjects.insert(db, <String, Object?>{
      Col.localId: id,
      Col.serverId: null,
      Col.syncState: SyncState.synced,
      'exam_profile_id': profileId,
      'name': kImportFallbackSubjectName,
      Col.createdAt: now,
      Col.updatedAt: now,
      Col.version: 1,
    });
    final ImportLocalSubjectMatch created = ImportLocalSubjectMatch(
      subjectId: id,
      name: kImportFallbackSubjectName,
      created: true,
      fallback: true,
    );
    cache?[fallbackKey] = created;
    cache?[key] = created;
    return created;
  }

  if (key.isEmpty) {
    // 文件里没写科目名：
    //   - 界面选了科目 → 兜底到所选科目；
    //   - 没选 → createFallback 时走「未分类」兜底（预览只读时 missing）。
    if (selectedHit != null) {
      AppLogger.instance.info(
        'LOCAL',
        '导入科目「(空)」→ 兜底到所选科目 ${selectedHit.name}',
      );
      cache?[key] = selectedHit;
      return selectedHit;
    }
    if (!createFallback) {
      return const ImportLocalSubjectMatch(missing: true);
    }
    return useFallback();
  }
  final ImportLocalSubjectMatch? cached = cache?[key];
  if (cached != null) return cached;

  // 三档匹配（与云端 server/import/resolve_subject.mjs 同口径）：
  //   exact     → 归一后相等
  //   contains  → 本地科目名包含文件里的名字（rowName.contains(fileKey)）
  //   contained → 文件里的名字包含本地科目名（fileKey.contains(rowName)）
  // 同档取名字最短的（与云端 shortest 一致）。
  final _SubjectTierHit? tierHit = _findFuzzySubjectRow(rows, key);
  if (tierHit != null) {
    final ImportLocalSubjectMatch hit = ImportLocalSubjectMatch(
      subjectId: tierHit.row['local_id'] as String?,
      name: _trim(tierHit.row['name']),
      matched: true,
    );
    cache?[key] = hit;
    if (tierHit.tier == _SubjectMatchTier.exact) {
      AppLogger.instance.info(
        'LOCAL',
        '导入科目「${_trim(name)}」→ 精确复用 ${hit.subjectId}',
      );
    } else {
      AppLogger.instance.info(
        'LOCAL',
        '导入科目「${_trim(name)}」→ 模糊复用 ${hit.subjectId}（${tierHit.tier.name}）',
      );
    }
    return hit;
  }
  AppLogger.instance.info(
    'LOCAL',
    '导入科目「${_trim(name)}」→ 未匹配到本地科目（createFallback=$createFallback）',
  );

  // 文件里的科目名在库里匹配不到 → 兜底到界面所选科目（不建「未分类」）。
  // 放在 `!createFallback` 之前：预览与正式导入都会返回同一个 selectedHit，
  // 两边的 unmatched 口径因此一致（都为 0）。
  if (selectedHit != null) {
    AppLogger.instance.info(
      'LOCAL',
      '导入科目「${_trim(name)}」未匹配到本地科目 → 兜底到所选科目 ${selectedHit.name}',
    );
    cache?[key] = selectedHit;
    return selectedHit;
  }

  if (!createFallback) {
    final ImportLocalSubjectMatch miss = ImportLocalSubjectMatch(
      name: _trim(name),
      missing: true,
    );
    cache?[key] = miss;
    return miss;
  }

  return useFallback();
}

/// 一次 `SELECT` 把整库 hash 收进内存。
///
/// 只取两列（`local_id` 用于 overwrite 定位，`content_hash` 用于判重），
/// 比 `listByUser` 全行解析快一个量级：后者要把 options/tags/generation_meta
/// 三个 JSON 列都 `jsonDecode` 一遍，111 题导入时纯属浪费。
Future<Map<String, String>> _loadExistingHashes(
  DatabaseExecutor db,
  String userId,
) async {
  final List<Map<String, Object?>> rows = await db.query(
    'questions',
    columns: <String>['local_id', 'content_hash'],
    where: 'user_id = ? AND deleted_at IS NULL',
    whereArgs: <Object?>[userId],
  );
  final Map<String, String> out = <String, String>{};
  for (final Map<String, Object?> row in rows) {
    final String hash = (row['content_hash'] as String?) ?? '';
    if (hash.isEmpty) continue;
    out[hash] = (row['local_id'] as String?) ?? '';
  }
  return out;
}

/// 单科目内的考点解析器：内存索引 + 缺则逐层创建。
///
/// 为什么按 subject 惰性全量加载而不是逐层查库：111 道题平均每题 2 层路径，
/// 就是 222 次查询；而一个科目的考点通常只有几十到几百个，一次 `SELECT` 全捞
/// 进内存后逐层匹配是纯内存操作。
///
/// `parent_id` 的 id 语义在这一层是**混的**：云同步下来的行 `parent_id` 存的是
/// 云端 id，而本地新建的行存的是 `local_id`（本地新建的 node 没有 server_id）。
/// 所以索引要同时认 `local_id` 与 `server_id` 两个身份，否则「云端父节点 + 本地子节点」
/// 这种混合树会匹配不到、每次都重建。
class _NodeResolver {
  _NodeResolver(this._db);

  final DatabaseExecutor _db;

  /// `subject_id` → 是否已加载。
  final Set<String> _loadedSubjects = <String>{};

  /// `subject_id` → (父身份 → 子行列表)。
  final Map<String, Map<String, List<Map<String, Object?>>>> _byParent =
      <String, Map<String, List<Map<String, Object?>>>>{};

  /// 本次创建的考点路径（`a/b`）。
  final List<String> createdPaths = <String>[];

  Future<void> _ensureLoaded(String subjectId) async {
    if (!_loadedSubjects.add(subjectId)) return;
    final List<Map<String, Object?>> rows = await _db.query(
      'knowledge_nodes',
      columns: <String>['local_id', 'server_id', 'parent_id', 'title'],
      where: 'subject_id = ?',
      whereArgs: <Object?>[subjectId],
    );
    final Map<String, List<Map<String, Object?>>> buckets =
        <String, List<Map<String, Object?>>>{};
    for (final Map<String, Object?> row in rows) {
      _bucket(buckets, (row['parent_id'] as String?) ?? '').add(row);
    }
    _byParent[subjectId] = buckets;
  }

  List<Map<String, Object?>> _bucket(
    Map<String, List<Map<String, Object?>>> buckets,
    String parentKey,
  ) {
    return buckets.putIfAbsent(parentKey, () => <Map<String, Object?>>[]);
  }

  /// 在 [parentLocalId] / [parentServerId] 之下找标题为 [title] 的子节点。
  ///
  /// 根层（[parentLocalId] 与 [parentServerId] 都为 null）只查 `parent_id IS NULL`。
  Map<String, Object?>? _findChild(
    String subjectId,
    String? parentLocalId,
    String? parentServerId,
    String title,
  ) {
    final Map<String, List<Map<String, Object?>>> buckets =
        _byParent[subjectId]!;
    final Set<String> parentKeys = <String>{};
    if (parentLocalId == null && parentServerId == null) {
      parentKeys.add('');
    } else {
      if (parentLocalId != null) parentKeys.add(parentLocalId);
      if (parentServerId != null) parentKeys.add(parentServerId);
    }
    final String wanted = title.toLowerCase();
    for (final String parentKey in parentKeys) {
      for (final Map<String, Object?> row
          in buckets[parentKey] ?? const <Map<String, Object?>>[]) {
        if (_trim(row['title']).toLowerCase() == wanted) return row;
      }
    }
    return null;
  }

  void _register(String subjectId, Map<String, Object?> row) {
    final Map<String, List<Map<String, Object?>>> buckets =
        _byParent[subjectId]!;
    final String parentKey = (row['parent_id'] as String?) ?? '';
    final List<Map<String, Object?>> bucket = _bucket(buckets, parentKey);
    // 新建节点的 parent_id 一定是我们自己的 local_id 或 null，所以只需这一个桶。
    for (final Map<String, Object?> existing in bucket) {
      if (existing['local_id'] == row['local_id']) return;
    }
    bucket.add(row);
  }

  /// 解析一条题目所属的考点，缺则创建。返回最末端节点的 `local_id`。
  ///
  /// 无科目时直接返回 null：`knowledge_nodes.subject_id` 是 NOT NULL，
  /// 没有科目的考点在库里没有归属，建出来就是脏数据。
  Future<String?> resolve(String? subjectId, List<String> path) async {
    if (subjectId == null || path.isEmpty) return null;
    await _ensureLoaded(subjectId);

    String? parentLocalId;
    String? parentServerId;
    String accumulated = '';

    for (final String raw in path) {
      final String title = _clipNodeTitle(raw);
      if (title.isEmpty) continue;
      accumulated = accumulated.isEmpty ? title : '$accumulated/$title';

      final Map<String, Object?>? hit = _findChild(
        subjectId,
        parentLocalId,
        parentServerId,
        title,
      );
      if (hit != null) {
        parentLocalId = hit['local_id'] as String?;
        parentServerId = hit['server_id'] as String?;
        AppLogger.instance.info(
          'LOCAL',
          '导入考点「$accumulated」→ 复用 ${parentLocalId ?? parentServerId}',
        );
        continue;
      }

      // 未命中才新建 —— 已按 parentKeys（local/server 双 id）+ 标题精确匹配。
      final String id = newLocalId();
      AppLogger.instance.info('LOCAL', '导入考点「$accumulated」→ 新建 local_id=$id');
      final String now = nowIso();
      final Map<String, Object?> row = <String, Object?>{
        Col.localId: id,
        Col.serverId: null,
        Col.syncState: SyncState.synced,
        'subject_id': subjectId,
        'title': title,
        'parent_id': parentLocalId,
        'weight_to_target': 0,
        Col.createdAt: now,
        Col.updatedAt: now,
        Col.version: 1,
      };
      await LocalDaos.knowledgeNodes.insert(_db, row);
      _register(subjectId, row);
      createdPaths.add(accumulated);
      parentLocalId = id;
      parentServerId = null;
    }
    return parentLocalId;
  }
}

/// 覆盖已有行时**只能**写这些列。
///
/// 不能直接拿 `toRow()` 当 update 的值：`toRow()` 带 `server_id: null`，
/// 覆盖一条云端同步下来的题会把它的 server_id 抹掉，下一次推送就会
/// 在云端重复创建一条（而不是更新原行）。`created_at` / `content_hash` /
/// `local_id` 由 `QuestionDao.updateQuestion` 负责剔除，这里再加一层保险。
Map<String, Object?> _overwriteValues(LocalQuestion q) {
  return <String, Object?>{
    'subject_id': q.subjectId,
    'knowledge_node_id': q.knowledgeNodeId,
    'import_filename': q.importFilename,
    'type': q.type,
    'stem': q.stem,
    'options': q.options.isEmpty
        ? null
        : jsonEncode(
            q.options.map((LocalQuestionOption o) => o.toJson()).toList(),
          ),
    'answer': q.answer,
    'analysis': q.analysis,
    'formula_text': q.formulaText,
    'difficulty': q.difficulty,
    'tags': q.tags.isEmpty ? null : jsonEncode(q.tags),
    'is_subjective': q.isSubjective ? 1 : 0,
    'generation_meta': q.generationMeta.isEmpty
        ? null
        : jsonEncode(q.generationMeta),
    'answer_spec': q.answerSpec.isEmpty ? null : jsonEncode(q.answerSpec),
  };
}

// ─────────────────────────────────────────────────────────────────────────────
// 主入口
// ─────────────────────────────────────────────────────────────────────────────

/// `.tillroad` 2.0 完整迁移通道：把 7 张附加表从 wire id 还原到当前库。
///
/// 必须在已经写好 questions / subjects / knowledge_nodes 的**同一个写事务**里
/// 调用，这样科目 / 考点 / 题目的新 local_id 才能被外键翻译复用。恢复顺序
/// 严格按父→子：exam_profiles → practice_sessions → attempts → defect_tickets
/// → actions → verifications → review_cycles。
///
/// [questionWireToLocal] 由导入主流程在题目落库后按 content_hash 回填：
/// wire id → 本库 questions.local_id。查不到的行再按 wire id 直接查本地。
/// 恢复失败由调用方 catch 并记 AppLogger.warn，不影响导入主结果。
/// 阶段6-A A6：`.tillroad` 2.0 导入时，在题目写入前先恢复目录表。
///
/// 顺序：exam_profiles → subjects → knowledge_nodes。三张表都用 **wire id 作
/// local_id 的恒等映射**（local_id = server_id = wire id），这样：
///   · 题目经 subjectIdToName/nodeIdToPath 翻译后按名称/路径命中真实目录行，
///     subject_id / knowledge_node_id 指向本库真实行，不留悬空 id；
///   · restoreTillroadTables 的 directoryLocalId 命中这些行后返回 wire id，
///     与「subject_id 保留原 wire」的既有口径一致（见 phase4_migrate_test ④）。
///
/// 幂等：按 server_id=? OR local_id=? 查到既有行就跳过，重复导入不重复建。
/// v1.0（extraTables 为空）严格 no-op —— 保持「v1.0 只导三张基础表」语义。
/// 普通 JSON 无目录表数据（directoryTables 为空），同样 no-op。
Future<void> restoreDirectoryTables({
  required DatabaseExecutor db,
  required String userId,
  required Map<String, List<Map<String, Object?>>> extraTables,
  required Map<String, List<Map<String, Object?>>> directoryTables,
}) async {
  if (extraTables.isEmpty) return;

  String text(Object? v) => v == null ? '' : v.toString().trim();
  String? nullableText(Object? v) {
    final String s = text(v);
    return s.isEmpty ? null : s;
  }

  int asInt(Object? v, [int fallback = 0]) {
    if (v is num) return v.round();
    return int.tryParse(text(v)) ?? fallback;
  }

  double? asDouble(Object? v) {
    if (v is num) return v.toDouble();
    return double.tryParse(text(v));
  }

  Future<String?> locate(String table, String identity) async {
    if (identity.isEmpty) return null;
    final List<Map<String, Object?>> rows = await db.query(
      table,
      columns: const <String>['local_id'],
      where: 'server_id = ? OR local_id = ?',
      whereArgs: <Object?>[identity, identity],
      limit: 1,
    );
    return rows.isEmpty ? null : rows.first['local_id'] as String?;
  }

  Future<void> insertIdentity(String table, Map<String, Object?> row) async {
    await db.insert(table, normalizeRow(row));
  }

  // 1) exam_profiles：目录表的父，必须先于 subjects 落库（_listUserSubjects 按
  //    p.user_id 过滤）。user_id 用运行时身份，保证导入后是当前账号可见的档案。
  for (final Map<String, Object?> row
      in extraTables['exam_profiles'] ?? const <Map<String, Object?>>[]) {
    final String wire = text(row['id']);
    if (wire.isEmpty || await locate('exam_profiles', wire) != null) continue;
    final String createdAt = text(row['created_at']).isEmpty
        ? nowIso()
        : text(row['created_at']);
    final String updatedAt = text(row['updated_at']).isEmpty
        ? createdAt
        : text(row['updated_at']);
    await insertIdentity('exam_profiles', <String, Object?>{
      'local_id': wire,
      'server_id': wire,
      'sync_state': SyncState.synced,
      'user_id': userId,
      'exam_type': nullableText(row['exam_type']),
      'target_label': nullableText(row['target_label']),
      'target_score': asDouble(row['target_score']),
      'subject_target': nullableText(row['subject_target']),
      'exam_date': nullableText(row['exam_date']),
      'daily_minutes': row['daily_minutes'] == null
          ? null
          : asInt(row['daily_minutes']),
      'source_scope': nullableText(row['source_scope']),
      'baseline': nullableText(row['baseline']),
      'status': nullableText(row['status']),
      'created_at': createdAt,
      'updated_at': updatedAt,
      'version': asInt(row['version'], 1),
    });
  }

  // 2) subjects：exam_profile_id 存 wire id（= 已落库档案的 local_id）。
  final String now = nowIso();
  for (final Map<String, Object?> row
      in directoryTables['subjects'] ?? const <Map<String, Object?>>[]) {
    final String wire = text(row['id']);
    if (wire.isEmpty || await locate('subjects', wire) != null) continue;
    await insertIdentity('subjects', <String, Object?>{
      'local_id': wire,
      'server_id': wire,
      'sync_state': SyncState.synced,
      'exam_profile_id': text(row['exam_profile_id']),
      'name': text(row['name']),
      'kind': nullableText(row['kind']),
      'created_at': now,
      'updated_at': now,
      'version': 1,
    });
  }

  // 3) knowledge_nodes：subject_id / parent_id 存 wire id（= 对应 local_id）。
  //    父节点即使排在子节点之后也不影响：外键存的是稳定 wire 恒等值。
  for (final Map<String, Object?> row
      in directoryTables['knowledge_nodes'] ?? const <Map<String, Object?>>[]) {
    final String wire = text(row['id']);
    if (wire.isEmpty || await locate('knowledge_nodes', wire) != null) continue;
    await insertIdentity('knowledge_nodes', <String, Object?>{
      'local_id': wire,
      'server_id': wire,
      'sync_state': SyncState.synced,
      'subject_id': text(row['subject_id']),
      'title': text(row['title']),
      'parent_id': nullableText(row['parent_id']),
      'freq_tag': nullableText(row['freq_tag']),
      'weight_to_target': asDouble(row['weight_to_target']) ?? 0.0,
      'created_at': now,
      'updated_at': now,
      'version': 1,
    });
  }
}

Future<void> restoreTillroadTables(
  DatabaseExecutor db,
  String userId,
  Map<String, List<Map<String, Object?>>> extraTables, {
  Map<String, String> questionWireToLocal = const <String, String>{},

  /// A7：逐表恢复失败时写入此列表（非致命，结果页据此显示告警）。
  List<String>? warnings,
}) async {
  // version '1.0' 文件没有这些键：严格 no-op。
  if (extraTables.isEmpty) return;

  String text(Object? v) => v == null ? '' : v.toString().trim();
  String? nullableText(Object? v) {
    final String s = text(v);
    return s.isEmpty ? null : s;
  }

  int asInt(Object? v, [int fallback = 0]) {
    if (v is num) return v.round();
    return int.tryParse(text(v)) ?? fallback;
  }

  double? asDouble(Object? v) {
    if (v is num) return v.toDouble();
    return double.tryParse(text(v));
  }

  int asBoolInt(Object? v, [bool fallback = false]) {
    if (v is bool) return v ? 1 : 0;
    if (v is num) return v != 0 ? 1 : 0;
    final String s = text(v).toLowerCase();
    if (s.isEmpty) return fallback ? 1 : 0;
    return (s == 'true' || s == '1') ? 1 : 0;
  }

  /// JSON 列在 SQLite 里存 TEXT；已经是字符串就原样保留。
  Object? asStoredText(Object? v) {
    if (v == null) return null;
    if (v is String) return v;
    return jsonEncode(v);
  }

  /// 冲突身份：文件行的 server_id 优先；没带 server_id 就把 wire id 当
  /// server_id 写入新库，这样重复导入同一份文件能命中同一行（保护本地数据）。
  String identityOf(Map<String, Object?> row) {
    final String serverId = text(row['server_id']);
    return serverId.isNotEmpty ? serverId : text(row['id']);
  }

  /// 按身份查本地行：命中则复用其 local_id（且跳过插入，不覆盖）。
  Future<String?> locateLocalId(String table, String identity) async {
    if (identity.isEmpty) return null;
    final List<Map<String, Object?>> rows = await db.query(
      table,
      columns: const <String>['local_id'],
      where: 'server_id = ? OR local_id = ?',
      whereArgs: <Object?>[identity, identity],
      limit: 1,
    );
    return rows.isEmpty ? null : rows.first['local_id'] as String?;
  }

  /// 目录表（subjects / knowledge_nodes）外键：按 wire id 查本库 local_id。
  /// 题目已由 importQuestionsLocally 建好科目 / 考点，这里不重复建；查不到
  /// 时回落原 wire id，与现有导入对科目 / 考点的口径一致。
  Future<String?> directoryLocalId(String table, String wireId) =>
      locateLocalId(table, wireId);

  Future<String?> questionLocalId(String wireId) async {
    if (wireId.isEmpty) return null;
    final String? mapped = questionWireToLocal[wireId];
    if (mapped != null) return mapped;
    final List<Map<String, Object?>> rows = await db.query(
      'questions',
      columns: const <String>['local_id'],
      where: 'server_id = ? OR local_id = ? OR content_hash = ?',
      whereArgs: <Object?>[wireId, wireId, wireId],
      limit: 1,
    );
    return rows.isEmpty ? null : rows.first['local_id'] as String?;
  }

  /// 6 张 local_id 主键表的统一恢复器：生成新 local_id、按身份查重、回填
  /// wireToLocal 供下游外键翻译。命中本地行时只建立映射、跳过插入。
  Future<Map<String, String>> restoreLocalIdTable({
    required String table,
    required List<Map<String, Object?>> rows,
    required bool includeUserId,
    required bool includeUpdatedAt,
    required Future<Map<String, Object?>> Function(
      Map<String, Object?> row,
      String localId,
      String now,
    )
    build,
  }) async {
    final Map<String, String> wireToLocal = <String, String>{};
    for (final Map<String, Object?> row in rows) {
      // A7：单行恢复失败只记告警、继续下一行与后续表（非致命）。
      try {
        final String wireId = text(row['id']);
        if (wireId.isEmpty) continue;
        final String identity = identityOf(row);
        final String? existing = await locateLocalId(table, identity);
        if (existing != null) {
          wireToLocal[wireId] = existing;
          continue;
        }
        final String localId = newLocalId();
        final String createdAt = text(row['created_at']).isEmpty
            ? nowIso()
            : text(row['created_at']);
        final String updatedAt = text(row['updated_at']).isEmpty
            ? createdAt
            : text(row['updated_at']);
        final Map<String, Object?> out = <String, Object?>{
          'local_id': localId,
          'server_id': identity,
          'sync_state': SyncState.synced,
          'created_at': createdAt,
          if (includeUpdatedAt) 'updated_at': updatedAt,
          'version': asInt(row['version'], 1),
          if (includeUserId) 'user_id': userId,
        };
        out.addAll(await build(row, localId, createdAt));
        await db.insert(table, normalizeRow(out));
        wireToLocal[wireId] = localId;
      } catch (e) {
        warnings?.add('恢复 $table 失败：$e');
        AppLogger.instance.warn('IMPORT', '恢复 $table 失败（其余行继续）：$e');
      }
    }
    return wireToLocal;
  }

  // 1) exam_profiles（父：defect_tickets.exam_profile_id 引用）
  final Map<String, String> profileToLocal = await restoreLocalIdTable(
    table: 'exam_profiles',
    rows: extraTables['exam_profiles'] ?? const <Map<String, Object?>>[],
    includeUserId: true,
    includeUpdatedAt: true,
    build: (row, localId, now) async => <String, Object?>{
      'exam_type': nullableText(row['exam_type']),
      'target_label': nullableText(row['target_label']),
      'target_score': asDouble(row['target_score']),
      'subject_target': nullableText(row['subject_target']),
      'exam_date': nullableText(row['exam_date']),
      'daily_minutes': asInt(row['daily_minutes']),
      'source_scope': nullableText(row['source_scope']),
      'baseline': nullableText(row['baseline']),
      'status': nullableText(row['status']),
    },
  );

  // 2) practice_sessions（父：attempts.session_id 引用）
  final Map<String, String> sessionToLocal = await restoreLocalIdTable(
    table: 'practice_sessions',
    rows: extraTables['practice_sessions'] ?? const <Map<String, Object?>>[],
    includeUserId: true,
    includeUpdatedAt: true,
    build: (row, localId, now) async {
      final String? subjectLocal = await directoryLocalId(
        'subjects',
        text(row['subject_id']),
      );
      final String? nodeLocal = await directoryLocalId(
        'knowledge_nodes',
        text(row['knowledge_node_id']),
      );
      return <String, Object?>{
        'subject_id': subjectLocal ?? nullableText(row['subject_id']),
        'knowledge_node_id':
            nodeLocal ?? nullableText(row['knowledge_node_id']),
        'source': nullableText(row['source']),
        'total': asInt(row['total']),
        'correct': asInt(row['correct']),
        'wrong': asInt(row['wrong']),
        'unjudged': asInt(row['unjudged']),
        'accuracy': asDouble(row['accuracy']),
      };
    },
  );

  // 3) attempts
  await restoreLocalIdTable(
    table: 'attempts',
    rows: extraTables['attempts'] ?? const <Map<String, Object?>>[],
    includeUserId: true,
    includeUpdatedAt: true,
    build: (row, localId, now) async {
      final String sessionWire = text(row['session_id']);
      final String questionWire = text(row['question_id']);
      final String? questionLocal = await questionLocalId(questionWire);
      return <String, Object?>{
        // question_id 是 NOT NULL：查不到时保留原 wire id，不让整行写失败。
        'question_id': questionLocal ?? questionWire,
        'session_id':
            (sessionWire.isEmpty ? null : sessionToLocal[sessionWire]) ??
            nullableText(row['session_id']),
        'is_correct': row['is_correct'] == null
            ? null
            : asBoolInt(row['is_correct']),
        'duration_ms': row['duration_ms'] == null
            ? null
            : asInt(row['duration_ms']),
        'answer_text': nullableText(row['answer_text']),
        'mock_exam_id': nullableText(row['mock_exam_id']),
        'grade_meta': asStoredText(row['grade_meta']),
      };
    },
  );

  // 4) defect_tickets（父：actions / verifications 引用）
  final Map<String, String> ticketToLocal = await restoreLocalIdTable(
    table: 'defect_tickets',
    rows: extraTables['defect_tickets'] ?? const <Map<String, Object?>>[],
    includeUserId: true,
    includeUpdatedAt: true,
    build: (row, localId, now) async {
      final String profileWire = text(row['exam_profile_id']);
      final String? nodeLocal = await directoryLocalId(
        'knowledge_nodes',
        text(row['knowledge_node_id']),
      );
      final String questionWire = text(row['question_id']);
      final String questionLocalWire = text(row['question_local_id']);
      final String? questionLocal = await questionLocalId(
        questionWire.isNotEmpty ? questionWire : questionLocalWire,
      );
      return <String, Object?>{
        'exam_profile_id':
            (profileWire.isEmpty ? null : profileToLocal[profileWire]) ??
            nullableText(row['exam_profile_id']),
        'knowledge_node_id':
            nodeLocal ?? nullableText(row['knowledge_node_id']),
        'question_id': questionLocal ?? nullableText(row['question_id']),
        'question_local_id':
            questionLocal ?? nullableText(row['question_local_id']),
        'stem_snapshot': asStoredText(row['stem_snapshot']),
        'options_snapshot': asStoredText(row['options_snapshot']),
        'answer_snapshot': asStoredText(row['answer_snapshot']),
        'question_type_snapshot': asStoredText(row['question_type_snapshot']),
        'q_type': nullableText(row['q_type']),
        'error_layer': nullableText(row['error_layer']),
        'error_cause': nullableText(row['error_cause']),
        'custom_reason': nullableText(row['custom_reason']),
        'priority': nullableText(row['priority']),
        'status': nullableText(row['status']) ?? 'DRAFT',
        'verification_round': asInt(row['verification_round'], 1),
        'reopen_count': asInt(row['reopen_count']),
        'reopen_reason': nullableText(row['reopen_reason']),
        'closed_at': nullableText(row['closed_at']),
      };
    },
  );

  // 5) actions（无 user_id 列）
  await restoreLocalIdTable(
    table: 'actions',
    rows: extraTables['actions'] ?? const <Map<String, Object?>>[],
    includeUserId: false,
    includeUpdatedAt: true,
    build: (row, localId, now) async {
      final String ticketWire = text(row['defect_ticket_local_id']);
      return <String, Object?>{
        'defect_ticket_local_id':
            (ticketWire.isEmpty ? null : ticketToLocal[ticketWire]) ??
            nullableText(row['defect_ticket_local_id']) ??
            '',
        'content': nullableText(row['content']) ?? '',
        'done': asBoolInt(row['done']),
        'due': nullableText(row['due']),
      };
    },
  );

  // 6) verifications（无 user_id、也没有 updated_at 列）
  await restoreLocalIdTable(
    table: 'verifications',
    rows: extraTables['verifications'] ?? const <Map<String, Object?>>[],
    includeUserId: false,
    includeUpdatedAt: false,
    build: (row, localId, now) async {
      final String ticketWire = text(row['defect_ticket_local_id']);
      return <String, Object?>{
        'defect_ticket_local_id':
            (ticketWire.isEmpty ? null : ticketToLocal[ticketWire]) ??
            nullableText(row['defect_ticket_local_id']) ??
            '',
        'stage': nullableText(row['stage']) ?? 'V1',
        'round': asInt(row['round'], 1),
        'verify_type': nullableText(row['verify_type']),
        // 导出端按设计文档保留该字段原值（非 wire id），不做翻译。
        'question_id': nullableText(row['question_id']),
        'result': nullableText(row['result']) ?? 'pending',
        'evidence': asStoredText(row['evidence']),
        'verified_at': nullableText(row['verified_at']),
      };
    },
  );

  // 7) review_cycles：PK 是 server_id（无 local_id），直接保留 wire id。
  // user_id + cycle_type + period 组合唯一，冲突则跳过（保护本地新增）。
  for (final Map<String, Object?> row
      in extraTables['review_cycles'] ?? const <Map<String, Object?>>[]) {
    try {
      final String serverId = text(row['id']);
      if (serverId.isEmpty) continue;
      final String? cycleType = nullableText(row['cycle_type']);
      final String? period = nullableText(row['period']);
      final List<Map<String, Object?>> existing = await db.query(
        'review_cycles',
        columns: const <String>['server_id'],
        where:
            "server_id = ? OR (user_id = ? AND COALESCE(cycle_type, '') = ? "
            "AND COALESCE(period, '') = ?)",
        whereArgs: <Object?>[serverId, userId, cycleType ?? '', period ?? ''],
        limit: 1,
      );
      if (existing.isNotEmpty) continue;
      final String createdAt = text(row['created_at']).isEmpty
          ? nowIso()
          : text(row['created_at']);
      final String updatedAt = text(row['updated_at']).isEmpty
          ? createdAt
          : text(row['updated_at']);
      await db.insert(
        'review_cycles',
        normalizeRow(<String, Object?>{
          'server_id': serverId,
          'sync_state': SyncState.synced,
          'user_id': userId,
          'cycle_type': cycleType,
          'period': period,
          'metrics': asStoredText(row['metrics']),
          'completed': asBoolInt(row['completed']),
          'created_at': createdAt,
          'updated_at': updatedAt,
          'version': asInt(row['version'], 1),
        }),
      );
    } catch (e) {
      warnings?.add('恢复 review_cycles 失败：$e');
      AppLogger.instance.warn('IMPORT', '恢复 review_cycles 失败（其余行继续）：$e');
    }
  }
}

/// 把一份导入文件直接写进本地 `questions` 表。**不联网**。
///
/// 四段进度（[ImportLocalPhase]）：解析 → 查重 → 写入 → 完成，
/// 每段至少回调一次 [onProgress]；写入阶段按 [kImportProgressStride] 条回调。
///
/// 永不抛异常：解析失败 / 库不可用 / 写入异常都收敛成
/// `ImportLocalResult(error: '...')`，UI 只需要判断 `error != null`。
Future<ImportLocalResult> importQuestionsLocally({
  required String filename,
  required List<int> bytes,
  String? subjectId,
  String? knowledgeNodeId,
  String subjectMode = kImportSubjectModeFromFile,
  String duplicateAction = kImportDuplicateSkip,
  void Function(ImportLocalProgress)? onProgress,
}) async {
  final Stopwatch watch = Stopwatch()..start();
  void report(ImportLocalPhase phase, [int current = 0, int total = 0]) {
    onProgress?.call(
      ImportLocalProgress(phase: phase, current: current, total: total),
    );
  }

  // 导入必须走本地：库不可用时**不能**静默退回云端（那会把题写进云端、
  // 本地题库却还是空的，用户以为导入成功但题库页看不到）。
  if (!kLocalDbReady) {
    return const ImportLocalResult(error: '本地数据库不可用');
  }

  final String userId = kDemoUserId;
  final bool uniform = subjectMode == kImportSubjectModeUniform;

  // ── 阶段 1：解析 ────────────────────────────────────────────────────────
  report(ImportLocalPhase.parsing);
  _ParsedFile parsed;
  try {
    parsed = _parseBytes(bytes, filename);
  } on FormatException catch (e) {
    return ImportLocalResult(
      error: e.message,
      elapsedMs: watch.elapsedMilliseconds,
    );
  } catch (e) {
    return ImportLocalResult(
      error: '解析失败：$e',
      elapsedMs: watch.elapsedMilliseconds,
    );
  }

  final List<_ParsedQuestion> all = parsed.questions;
  final int total = all.length + parsed.errors.length;
  if (total == 0) {
    return ImportLocalResult(
      error: '文件里没有可导入的题目',
      elapsedMs: watch.elapsedMilliseconds,
    );
  }

  final Database db;
  try {
    db = await LocalDb.instance.database;
  } catch (e) {
    return ImportLocalResult(
      error: '本地数据库不可用：$e',
      elapsedMs: watch.elapsedMilliseconds,
    );
  }

  // ── 阶段 2：查重 ────────────────────────────────────────────────────────
  report(ImportLocalPhase.deduping, 0, all.length);
  Map<String, String> existing;
  try {
    existing = await _loadExistingHashes(db, userId);
  } catch (e) {
    return ImportLocalResult(
      error: '查重失败：$e',
      elapsedMs: watch.elapsedMilliseconds,
    );
  }

  final List<String> errors = <String>[...parsed.errors];
  final List<ImportLocalDuplicate> duplicates = <ImportLocalDuplicate>[];
  final List<_ParsedQuestion> toWrite = <_ParsedQuestion>[];
  // 文件内判重：第一次出现过的 hash 集合。用户经常把一个文件重复拼两遍，
  // 或者同一份题库导出的两份文件被一起选中，所以文件内也要查。
  final Set<String> seenInFile = <String>{};
  int duplicated = 0;
  int overwritten = 0;
  int failed = 0;
  final List<String> overwriteFailures = <String>[];
  // A7：7 张附加表逐张恢复的失败收集（非致命，不影响题目主结果）。
  final List<String> restoreWarnings = <String>[];

  for (final _ParsedQuestion q in all) {
    final String hash = questionContentHash(
      q.stem,
      options: q.options.isEmpty
          ? null
          : q.options.map((LocalQuestionOption o) => o.toJson()).toList(),
      formula: q.formulaText,
    );
    q.contentHash = hash;

    if (!seenInFile.add(hash)) {
      duplicated++;
      if (duplicates.length < kImportMaxDuplicateDetails) {
        duplicates.add(
          ImportLocalDuplicate(
            localId: '',
            stemPreview: q.stem,
            type: q.type,
            contentHash: hash,
            inFile: true,
          ),
        );
      }
      continue;
    }
    final String? existingId = existing[hash];
    if (existingId == null) {
      toWrite.add(q);
      continue;
    }
    if (duplicateAction == kImportDuplicateOverwrite) {
      q.overwriteTargetId = existingId;
      toWrite.add(q);
      continue;
    }
    duplicated++;
    if (duplicates.length < kImportMaxDuplicateDetails) {
      duplicates.add(
        ImportLocalDuplicate(
          localId: existingId,
          stemPreview: q.stem,
          type: q.type,
          contentHash: hash,
        ),
      );
    }
  }

  // ── 阶段 3：写入（单事务）──────────────────────────────────────────────
  report(ImportLocalPhase.writing, 0, toWrite.length);
  final Map<String, ImportLocalSubjectMatch> subjectCache =
      <String, ImportLocalSubjectMatch>{};
  final Map<String, ImportLocalSubjectCount> subjectTally =
      <String, ImportLocalSubjectCount>{};
  final List<String> unmatched = <String>[];
  ImportLocalSubjectMatch? uniformMatch;
  int added = 0;
  int writtenNodesCreated = 0;
  final List<String> createdNodePaths = <String>[];

  try {
    await db.transaction((Transaction txn) async {
      // A6：题目写入前先恢复目录表（wire id 恒等映射），让题目按名/路径命中真实
      // 科目与考点；失败只记告警、不阻断题目导入（题目仍可走未分类兜底）。
      try {
        await restoreDirectoryTables(
          db: txn,
          userId: userId,
          extraTables: parsed.extraTables,
          directoryTables: parsed.directoryTables,
        );
      } catch (e) {
        restoreWarnings.add('恢复目录表失败：$e');
        AppLogger.instance.warn('IMPORT', '恢复目录表失败（题目仍继续导入）：$e');
      }
      final _NodeResolver resolver = _NodeResolver(txn);
      final List<LocalQuestion> rows = <LocalQuestion>[];
      int progress = 0;

      for (final _ParsedQuestion q in toWrite) {
        // 科目
        ImportLocalSubjectMatch match;
        if (uniform) {
          match = uniformMatch ??= await localImportSubjectMatch(
            db: txn,
            userId: userId,
            uniformSubjectId: subjectId,
          );
        } else {
          // 批次2（m59429 问题4）：界面所选科目作为 from_file 的兜底。
          //   - 文件里科目名为空 / 匹配不到 → selectedSubjectId 解析出的科目；
          //   - 没有所选科目（旧调用方）→ 保持原行为（空名 missing、未匹配走未分类）。
          match = await localImportSubjectMatch(
            db: txn,
            userId: userId,
            name: q.subjectName,
            cache: subjectCache,
            selectedSubjectId: subjectId,
          );
          if (match.missing &&
              !match.uniform &&
              (q.subjectName ?? '').isNotEmpty) {
            if (!unmatched.contains(q.subjectName)) {
              unmatched.add(q.subjectName!);
            }
          }
        }

        // 考点
        String? nodeId;
        if (uniform && (knowledgeNodeId ?? '').isNotEmpty) {
          nodeId = knowledgeNodeId;
        } else if (q.nodePath.isNotEmpty) {
          nodeId = await resolver.resolve(match.subjectId, q.nodePath);
        }

        final String now = nowIso();
        final LocalQuestion row = LocalQuestion(
          localId: newLocalId(),
          userId: userId,
          subjectId: match.subjectId,
          knowledgeNodeId: nodeId,
          batchId: null,
          importFilename: filename,
          type: q.type,
          stem: q.stem,
          options: q.options,
          answer: q.answer,
          analysis: q.analysis,
          formulaText: q.formulaText,
          difficulty: q.difficulty,
          tags: q.tags,
          isSubjective: q.isSubjective,
          isOfficial: false,
          contentHash: q.contentHash!,
          generationMeta: q.generationMeta,
          answerSpec: q.answerSpec,
          createdAt: now,
          updatedAt: now,
          version: 1,
        );

        final String? target = q.overwriteTargetId;
        if (target != null) {
          final int rows = await const QuestionDao().updateQuestion(
            txn,
            target,
            _overwriteValues(row),
          );
          if (rows > 0) {
            overwritten++;
          } else {
            // D：影响行数 0 说明目标行没匹配上（被删/被改 id），不能算覆盖成功。
            failed++;
            if (overwriteFailures.length < kImportMaxDuplicateDetails) {
              overwriteFailures.add(target);
            }
          }
        } else {
          rows.add(row);
          added++;
        }

        // 科目分布统计（按归一后的名字聚合，避免「数学」与「数学 」两组）。
        final String tallyKey;
        final String tallyName;
        if (uniform) {
          tallyKey = match.subjectId ?? '';
          tallyName = match.name.isEmpty ? '所选科目' : match.name;
        } else if (match.selectedFallback) {
          // 批次2：兜底到界面所选科目 → 按所选科目聚合，不把空名/匹配不上的
          // 文件内名字当成单独一组（否则结果页会出现「未分类」+ 原文件名两组）。
          tallyKey = 'selected:${match.subjectId ?? ''}';
          tallyName = match.name.isEmpty
              ? kImportFallbackSubjectName
              : match.name;
        } else {
          tallyKey = _normalizeSubjectKey(q.subjectName);
          tallyName = q.subjectName ?? kImportFallbackSubjectName;
        }
        final ImportLocalSubjectCount? prev = subjectTally[tallyKey];
        subjectTally[tallyKey] = ImportLocalSubjectCount(
          subjectId: match.subjectId,
          name: (prev != null && prev.name.isNotEmpty) ? prev.name : tallyName,
          count: (prev?.count ?? 0) + 1,
          created: (prev?.created ?? false) || match.created,
        );

        progress++;
        if (progress % kImportProgressStride == 0) {
          report(ImportLocalPhase.writing, progress, toWrite.length);
        }
      }

      // 单 Batch：`insertQuestions` 内部就是 `db.batch()` + `commit()`。
      if (rows.isNotEmpty) {
        await const QuestionDao().insertQuestions(txn, rows);
      }

      // `.tillroad` 2.0 完整迁移：题目与科目/考点落库后恢复 7 张附加表。
      // 恢复失败只记日志，不让整个导入崩；added/duplicated/... 主结果不变。
      try {
        final Map<String, String> questionWireToLocal = <String, String>{};
        if (parsed.extraTables.isNotEmpty) {
          final List<Map<String, Object?>> insertedQuestions = await txn.query(
            'questions',
            columns: const <String>['local_id', 'content_hash'],
            where: 'user_id = ? AND deleted_at IS NULL',
            whereArgs: <Object?>[userId],
          );
          final Map<String, String> hashToLocal = <String, String>{};
          for (final Map<String, Object?> q in insertedQuestions) {
            final Object? hash = q['content_hash'];
            final Object? localId = q['local_id'];
            if (hash != null && localId != null) {
              hashToLocal['$hash'] = '$localId';
            }
          }
          for (final _ParsedQuestion q in parsed.questions) {
            if (q.wireId.isEmpty || q.contentHash == null) continue;
            final String? localId = hashToLocal[q.contentHash];
            if (localId != null) questionWireToLocal[q.wireId] = localId;
          }
        }
        await restoreTillroadTables(
          txn,
          userId,
          parsed.extraTables,
          questionWireToLocal: questionWireToLocal,
          warnings: restoreWarnings,
        );
      } catch (e) {
        AppLogger.instance.warn('IMPORT', '恢复 .tillroad 附加表失败（导入主结果不受影响）：$e');
      }

      writtenNodesCreated = resolver.createdPaths.length;
      createdNodePaths.addAll(resolver.createdPaths);
    });
  } catch (e) {
    return ImportLocalResult(
      error: '写入本地失败：$e',
      duplicates: duplicates,
      errors: errors,
      elapsedMs: watch.elapsedMilliseconds,
      warnings: restoreWarnings,
    );
  }

  // ── 阶段 4：完成 ────────────────────────────────────────────────────────
  report(ImportLocalPhase.done, total, total);

  // 任务 m52673/F + P0.3：subject_id 分布（含 'null' 桶）写进日志，纯函数
  // 实现见 summarizeSubjectIdDistribution，边界由 T4 单测覆盖。
  final Map<String, int> subjectIdCounts = summarizeSubjectIdDistribution(
    subjectTally.values,
  );
  AppLogger.instance.info(
    'IMPORT',
    '导入完成：${added + overwritten} 题，subject_id 分布：$subjectIdCounts',
  );

  return ImportLocalResult(
    added: added,
    duplicated: duplicated,
    overwritten: overwritten,
    failed: parsed.errors.length + failed,
    overwriteFailures: overwriteFailures,
    duplicates: duplicates,
    errors: errors,
    subjectMatches: subjectTally.values.toList(growable: false),
    subjectMatch: uniformMatch,
    nodesCreated: writtenNodesCreated,
    createdNodePaths: createdNodePaths,
    unmatchedSubjects: unmatched,
    elapsedMs: watch.elapsedMilliseconds,
    warnings: restoreWarnings,
  );
}

/// 预览：只解析 + 查重，**不写库**。
///
/// 与 [importQuestionsLocally] 共用同一套解析/查重代码（同一个 `_parseBytes`
/// 与同一个 hash 口径），所以「预览说 3 道新增，正式导入就会新增 3 道」是
/// 结构上保证的，不靠两套逻辑对齐。
Future<ImportLocalPreview> previewImportLocally({
  required String filename,
  required List<int> bytes,
  String? subjectId,
  String? knowledgeNodeId,
  String subjectMode = kImportSubjectModeFromFile,
}) async {
  if (!kLocalDbReady) {
    return const ImportLocalPreview(error: '本地数据库不可用');
  }
  final String userId = kDemoUserId;
  final bool uniform = subjectMode == kImportSubjectModeUniform;

  _ParsedFile parsed;
  try {
    parsed = _parseBytes(bytes, filename);
  } on FormatException catch (e) {
    return ImportLocalPreview(error: e.message);
  } catch (e) {
    return ImportLocalPreview(error: '解析失败：$e');
  }

  final Map<String, String> existing;
  try {
    final Database db = await LocalDb.instance.database;
    existing = await _loadExistingHashes(db, userId);
  } catch (e) {
    return ImportLocalPreview(
      total: parsed.questions.length,
      parseErrors: parsed.errors,
      error: '本地数据库不可用：$e',
    );
  }

  final Set<String> seenInFile = <String>{};
  final List<ImportLocalDuplicate> duplicates = <ImportLocalDuplicate>[];
  final Map<String, ImportLocalSubjectCount> tally =
      <String, ImportLocalSubjectCount>{};
  final List<String> unmatched = <String>[];
  int newCount = 0;

  // 界面所选科目（from_file 模式的兜底）：与正式导入口径一致 —— 解析成
  // subjects.local_id，解析不到则 selectedHit 为 null、走原有逻辑。
  final Database previewDb = await LocalDb.instance.database;
  final ImportLocalSubjectMatch? selectedHit = await _resolveSelectedSubjectHit(
    previewDb,
    userId,
    subjectId,
  );
  // 与正式导入一致的三档匹配（exact > contains > contained，同档取最短）：
  // 预览只读、不建科目；空名且没选科目时按「未分类」聚合、不报 unmatched
  // （正式导入 createFallback=true 时会把它建出来）。
  final List<Map<String, Object?>> previewRows = await _listUserSubjects(
    previewDb,
    userId,
  );
  final String previewFallbackKey = _normalizeSubjectKey(
    kImportFallbackSubjectName,
  );
  String? previewFallbackId;
  for (final Map<String, Object?> row in previewRows) {
    if (_normalizeSubjectKey(row['name']) == previewFallbackKey) {
      previewFallbackId = row['local_id'] as String?;
      break;
    }
  }
  // tally 中已解析到落点的分组（selected / 未分类 / 模糊命中）：
  // 剩下没解析到的才是真正要报给用户看的「未匹配」。
  final Set<String> previewResolved = <String>{};

  void countSelected() {
    final ImportLocalSubjectMatch hit = selectedHit!;
    final String selKey = 'selected:${hit.subjectId ?? ''}';
    previewResolved.add(selKey);
    final ImportLocalSubjectCount? prev = tally[selKey];
    tally[selKey] = ImportLocalSubjectCount(
      subjectId: hit.subjectId,
      name: (prev != null && prev.name.isNotEmpty) ? prev.name : hit.name,
      count: (prev?.count ?? 0) + 1,
    );
  }

  void countSubject(String? name) {
    if (uniform) return;
    final String key = _normalizeSubjectKey(name);
    final String displayName = _trim(name);
    if (key.isEmpty) {
      if (selectedHit != null) {
        countSelected();
        return;
      }
      final String unclassifiedKey = 'unclassified:$previewFallbackKey';
      previewResolved.add(unclassifiedKey);
      final ImportLocalSubjectCount? prev = tally[unclassifiedKey];
      tally[unclassifiedKey] = ImportLocalSubjectCount(
        subjectId: previewFallbackId,
        name: kImportFallbackSubjectName,
        count: (prev?.count ?? 0) + 1,
      );
      return;
    }
    // 三档匹配命中本地已有科目 → 归到那个科目的 subjectId（与正式导入一致）。
    final _SubjectTierHit? tierHit = _findFuzzySubjectRow(previewRows, key);
    if (tierHit != null) {
      previewResolved.add(key);
      final ImportLocalSubjectCount? prev = tally[key];
      tally[key] = ImportLocalSubjectCount(
        subjectId: tierHit.row['local_id'] as String?,
        name: (prev != null && prev.name.isNotEmpty) ? prev.name : displayName,
        count: (prev?.count ?? 0) + 1,
      );
      return;
    }
    if (selectedHit != null) {
      countSelected();
      return;
    }
    final ImportLocalSubjectCount? prev = tally[key];
    tally[key] = ImportLocalSubjectCount(
      name: displayName,
      count: (prev?.count ?? 0) + 1,
    );
  }

  for (final _ParsedQuestion q in parsed.questions) {
    final String hash = questionContentHash(
      q.stem,
      options: q.options.isEmpty
          ? null
          : q.options.map((LocalQuestionOption o) => o.toJson()).toList(),
      formula: q.formulaText,
    );
    countSubject(q.subjectName);

    if (!seenInFile.add(hash)) {
      if (duplicates.length < kImportMaxDuplicateDetails) {
        duplicates.add(
          ImportLocalDuplicate(
            localId: '',
            stemPreview: q.stem,
            type: q.type,
            contentHash: hash,
            inFile: true,
          ),
        );
      }
      continue;
    }
    final String? existingId = existing[hash];
    if (existingId != null) {
      if (duplicates.length < kImportMaxDuplicateDetails) {
        duplicates.add(
          ImportLocalDuplicate(
            localId: existingId,
            stemPreview: q.stem,
            type: q.type,
            contentHash: hash,
          ),
        );
      }
      continue;
    }
    newCount++;
  }

  // 预览阶段的科目匹配只做只读判断，不建兜底科目：预检不该产生副作用，
  // 否则用户取消导入后会留下一个空的「未分类」。
  for (final MapEntry<String, ImportLocalSubjectCount> entry in tally.entries) {
    if (previewResolved.contains(entry.key)) continue;
    if (!unmatched.contains(entry.value.name)) {
      unmatched.add(entry.value.name);
    }
  }

  return ImportLocalPreview(
    total: parsed.questions.length,
    newCount: newCount,
    duplicateCount: parsed.questions.length - newCount,
    duplicates: duplicates,
    parseErrors: parsed.errors,
    subjectCounts: tally.values.toList(growable: false),
    unmatchedSubjects: unmatched,
  );
}
