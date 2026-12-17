// 缺陷单 API（FE-03 联调）。
//
// 职责：把后端 JSON 映射成界面已在用的 `DefectTicket`。
// 手写映射而不是 json_serializable —— 任务书明确不引序列化库，
// 而且这里要处理三处**后端与界面模型的真实差异**（见下方注释），
// 代码生成器反而会把差异藏起来。
//
// ── 与后端契约的三处差异（已用 curl 实测确认，不是猜测）────────────────────
//
// 1) 后端返回 `status`，界面模型叫 `stage` 语义（V1/V2/V3 是"阶段"）。
//    这里读 `status`，映射到 DefectStatus。
//
// 2) 后端 `GET /users/:id/defect-tickets` 与 `GET /defect-tickets/:id` 都用
//    `SELECT *`，**不 JOIN** knowledge_nodes / subjects，响应里既没有
//    `knowledge_node_title` 也没有 `subject_name`（只有 id）。
//    → 考点名退化为「考点 {id 前 8 位}」，科目名留空字符串。
//    这是后端待补的 JOIN，已记入遗留项；前端不伪造中文名。
//
// 3) 后端 `defect_tickets.verification_state` 这个 jsonb 列恒为默认值
//    `{"v1":"pending","v2":"pending","v3":"pending"}` —— 它由写路径维护，
//    而 seed / 当前写接口并未同步它。真正可信的验证结果是
//    `verifications` 数组（每条有 stage/round/result）。
//    → 详情页从 `verifications` 推导 v1/v2/v3；列表页不需要该字段。
//
// 另外：后端没有 `defect_events` 表，所以 `statusHistory` 无法造假历史，
// 只按「创建時間 + 当前状态」构造两个节点（任务书 C3 已明确此取舍）。

// 题型中文标签复用题库层的唯一口径（kQuestionTypeLabels），避免同一个题型
// 在题库页和缺陷单里显示成两个名字。
import 'question_api.dart';

/// 内部用：三个验证阶段的稳定键，避免用字符串做 map key。
enum VerifyStage { v1, v2, v3 }

/// 验证类型的中文标签与**阶段白名单**（与 `core/index.mjs` 的 `STAGE_WINDOWS` 一致）。
///
/// 注意：任务书里写「V3 只能选限时模考/讲题」，但后端 `core/index.mjs:40-44`
/// 的 `STAGE_WINDOWS.V3.types` 只有 `['timed_mock']`，`teach_back` 属于 V1。
/// 前端按 core 常量走（否则 V3 选讲题会被后端 400 拒），不一致已记入答复。
const Map<String, String> kVerifyTypeLabels = <String, String>{
  'redo_hidden': '无答案重做',
  'similar_variant': '同类变式',
  'new_question': '新题识别',
  'timed_mock': '限时模考',
  'teach_back': '讲题',
  'peer_check': '同伴抽验',
};

/// 某阶段允许的验证类型（顺序与 core 白名单一致，便于界面稳定排序）。
List<String> verifyTypesForStage(String stage) => switch (stage.toUpperCase()) {
      'V1' => const <String>['redo_hidden', 'similar_variant', 'teach_back'],
      'V2' => const <String>['new_question'],
      'V3' => const <String>['timed_mock'],
      _ => const <String>[],
    };

/// 错因层级候选。
///
/// 后端 `defect_tickets.error_layer` 是 **text 自由文本**（`schema.sql:299`），
/// 不是枚举，所以这里只管界面选项；用户仍可能从其他端写入自定义层级，
/// 前端展示时应以接口返回值为准（不在这里做白名单校验）。
/// 取值来自开发文档 `题路TillRoad-开发文档初稿.md:499`「行测六层」。
const List<String> kErrorLayerOptions = <String>[
  '知道',
  '识别',
  '执行',
  '抗压',
  '策略取舍',
  '稳定迁移',
  kCustomErrorLayerValue,
];

/// 「自定义」哨兵值 —— **只是 UI 层的第 7 个选项**，不是后端 `error_layer` 的取值。
///
/// 后端 `defect_tickets.error_layer` 是自由文本，但工程内其它地方（统计、筛选、
/// 练习模式默认值）都按「行测六层」枚举使用它。若把「自定义」两个字直接当作
/// `error_layer` 传上去，这些按枚举口径统计的地方就会多出一个层级。
/// → 约定：选「自定义」时，`error_layer` 仍传六层枚举里的一个值（缺省
/// [kPracticeDefaultErrorLayer]），用户填的文本走新字段 `custom_reason`。
const String kCustomErrorLayerValue = '自定义';
/// 练习模式 R2：自动建缺陷单时用的默认错因层级。
///
/// 从「行测六层」里挑最接近「练习中没掌握」的一层 —— 其实是**识别**层：
/// 练习没做对，多半是「当时就没想起来/没认出来」，而不是执行算错了。
/// 后端 `error_layer` 是自由文本，这里只是给个合理默认值。
const String kPracticeDefaultErrorLayer = '识别';

/// 禁用语（与 `core/index.mjs:29-31` 的 `FORBIDDEN_PHRASES` 逐字一致）。
/// 前端做**内联预校验**，减少一次往返；后端仍是最终权威。
const List<String> kForbiddenPhrases = <String>[
  '粗心',
  '马虎',
  '没掌握',
  '我懂了',
  '大意',
  '差不多',
  '忘了',
];

/// 返回文本中命中的禁用语（空列表表示通过）。
List<String> findForbiddenPhrases(String text) =>
    kForbiddenPhrases.where(text.contains).toList(growable: false);

/// 缺陷单关联的一道题（`GET /defect-tickets/:id/questions` 的一项）。
///
/// 后端字段：`id`(关联记录 id) / `question_id` / `sort` / `stem` / `type` /
/// `source` / `difficulty` / `created_at`。
class DefectLinkedQuestion {
  const DefectLinkedQuestion({
    required this.id,
    required this.questionId,
    required this.sort,
    required this.stem,
    required this.type,
    required this.source,
    required this.difficulty,
    required this.createdAt,
  });

  /// 关联记录自身的 id（不是题目 id）。
  final String id;

  /// 题目 id（关联/移除/排序都用它）。
  final String questionId;

  /// 排序序号（小的在前）。
  final int sort;

  /// 题干（可能很长，列表里截断显示）。
  final String stem;

  /// 题型原始值（如 `choice`）。
  final String type;

  /// 题目来源（如 `import`）。
  final String source;

  /// 难度（后端可能是数字或字符串，统一成字符串）。
  final String difficulty;

  /// 关联时间。
  final DateTime? createdAt;

  /// 题型中文标签（复用题库层口径）。
  String get typeLabel => questionTypeLabel(type);

  factory DefectLinkedQuestion.fromJson(Map<String, Object?> json) {
    return DefectLinkedQuestion(
      id: _linkedStr(json['id']),
      questionId: _linkedStr(json['question_id']),
      sort: _linkedInt(json['sort']),
      stem: _linkedStr(json['stem']),
      type: _linkedStr(json['type']),
      source: _linkedStr(json['source']),
      difficulty: _linkedStr(json['difficulty']),
      createdAt: _linkedDate(json['created_at']),
    );
  }

  @override
  String toString() => 'DefectLinkedQuestion($questionId, sort=$sort)';
}

/// 关联题目弹层里的候选项（`GET /questions` 的最小解析）。
class SelectableQuestion {
  const SelectableQuestion({
    required this.id,
    required this.stem,
    required this.type,
  });

  final String id;
  final String stem;
  final String type;

  /// 题型中文标签（复用题库层口径）。
  String get typeLabel => questionTypeLabel(type);

  factory SelectableQuestion.fromJson(Map<String, Object?> json) {
    return SelectableQuestion(
      id: _linkedStr(json['id']),
      stem: _linkedStr(json['stem']),
      type: _linkedStr(json['type']),
    );
  }

  @override
  String toString() => 'SelectableQuestion($id)';
}

String _linkedStr(Object? value) {
  if (value == null) return '';
  if (value is String) return value;
  return '$value';
}

int _linkedInt(Object? value) {
  if (value is int) return value;
  if (value is num) return value.toInt();
  if (value is String) return int.tryParse(value.trim()) ?? 0;
  return 0;
}

DateTime? _linkedDate(Object? value) {
  if (value is! String || value.trim().isEmpty) return null;
  return DateTime.tryParse(value.trim());
}
