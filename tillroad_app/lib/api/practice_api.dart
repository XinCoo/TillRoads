// 练习模式 API（练习 R1）。
//
// 职责：把后端四个练习端点映射成界面模型 ——
//   · GET  /questions/practice?subject_id=&knowledge_node_id=&count=&source=  抽题
//   · POST /practice-sessions                                            提交一次练习
//   · GET  /practice-sessions?limit=&offset=                              练习历史
//   · GET  /practice-sessions/:id                                        单次详情
//
// ── 三条与后端契约对齐的要点 ───────────────────────────────────────────────
// 1) **归属只认 token**：请求体里没有 user_id，前端也不该传（传了也会被
//    server/index.mjs 改写成 token 用户）。归属隔离在服务端做。
// 2) **公共题没有答案**：后端在仓储层就把公共题（owner_user_id IS NULL）的
//    answer 置 null，所以前端拿到的 `answer == null` 时必须显示「请自评」，
//    不能当成「这题没答案」。
// 3) **统计口径在服务端**：correct/wrong/accuracy 由服务端按作答明细算，
//    客户端传什么都改不了。前端本地判分只用于「让用户立刻看到结果」。

/// 抽题来源。
enum PracticeSource {
  /// 只抽自己的题（有标准答案，可自动判分）。
  mine('mine', '我导入的'),

  /// 只抽公共题（没有标准答案，要自评）。
  public('public', '公共题'),

  /// 公共题 + 自己的题。
  all('all', '全部');

  const PracticeSource(this.wire, this.label);

  final String wire;
  final String label;

  static PracticeSource fromWire(String? value) {
    for (final PracticeSource s in PracticeSource.values) {
      if (s.wire == value) return s;
    }
    return PracticeSource.all;
  }
}

/// 练习里的一道题。
///
/// 与 `BankQuestion` 的区别：**带 answer**（自己的题才有），
/// 并且多一个 `hasAnswer` 告诉前端「能不能自动判分」。
class PracticeQuestion {
  const PracticeQuestion({
    required this.id,
    required this.stem,
    required this.type,
    this.subjectId,
    this.knowledgeNodeId,
    this.options = const <PracticeOption>[],
    this.answer,
    this.analysis,
    this.difficulty,
    this.isSubjective = false,
    this.isMine = false,
    this.hasAnswer = false,
    this.answerSpec,
  });

  final String id;
  final String stem;
  final String type;
  final String? subjectId;
  final String? knowledgeNodeId;
  final List<PracticeOption> options;

  /// 标准答案（自己的题才有；公共题恒为 null）。
  final String? answer;
  final String? analysis;
  final String? difficulty;
  final bool isSubjective;

  /// 是否是自己的题。
  final bool isMine;

  /// 是否有标准答案 → false 时前端要「请自评」。
  final bool hasAnswer;

  /// 这道题的判分规格原始值（questions.answer_spec 解析后的 Map）。
  /// 空 / 未审核时判分引擎自动回退自评，绝不误判。
  final Object? answerSpec;

  /// 题型标签（跟题库页保持同一套说法）。
  String get typeLabel {
    switch (type) {
      case 'choice':
        return '选择题';
      case 'multi':
        return '多选题';
      case 'judge':
        return '判断题';
      case 'fill':
        return '填空题';
      case 'calculation':
        return '计算题';
      case 'short_answer':
        return '简答题';
      case 'subjective':
        return '主观题';
      case 'essay':
        return '论述题';
      case 'material':
        return '材料题';
      default:
        return type;
    }
  }

  /// 是不是多选（多选判分要按集合比，不能按字符串比）。
  bool get isMulti => type == 'multi';

  /// 主观题没有选项，只能自评。
  bool get isObjective =>
      !isSubjective &&
      type != 'short_answer' &&
      type != 'subjective' &&
      type != 'essay' &&
      type != 'material';

  /// 该题是不是「写文本作答」而不是「点选项」。
  ///
  /// ★ m42080：填空题（fill）/ 计算题（calculation）/ 简答题 都能写在文本里，
  ///   却没选项。以前作答页只判 `options.isEmpty` 就弹「这是一道主观题」，
  ///   结果填空题根本没有输入框、永远答不了。
  ///   口径与服务端 isAutoGradable 及模考页 wantsFreeText 保持一致。
  bool get wantsFreeText =>
      type == 'fill' ||
      type == 'calculation' ||
      type == 'short_answer' ||
      isSubjective ||
      type == 'essay';

  static PracticeQuestion fromJson(Map<String, Object?> json) {
    final Object? rawOptions = json['options'];
    final List<PracticeOption> options = <PracticeOption>[];
    if (rawOptions is List) {
      int index = 0;
      for (final Object? item in rawOptions) {
        final String fallbackKey = String.fromCharCode(65 + index);
        index++;
        if (item is String) {
          final String text = item.trim();
          if (text.isEmpty) continue;
          final RegExpMatch? m = RegExp(
            r'^([A-Za-z])\s*[.、．:：)]?\s*(.*)$',
          ).firstMatch(text);
          options.add(
            PracticeOption(
              key: m == null ? fallbackKey : m.group(1)!.toUpperCase(),
              text: m == null ? text : m.group(2)!,
            ),
          );
        } else if (item is Map) {
          final Map<String, Object?> m = item.cast<String, Object?>();
          final String key = _str(m['key']).trim();
          final String text = _str(m['text']).trim().isNotEmpty
              ? _str(m['text']).trim()
              : _str(m['value']).trim();
          if (text.isEmpty) continue;
          options.add(
            PracticeOption(
              key: key.isEmpty ? fallbackKey : key.toUpperCase(),
              text: text,
            ),
          );
        }
      }
    }
    return PracticeQuestion(
      id: _str(json['id']),
      stem: _str(json['stem']),
      type: _str(json['type']),
      subjectId: _strOrNull(json['subject_id']),
      knowledgeNodeId: _strOrNull(json['knowledge_node_id']),
      options: options,
      answer: _strOrNull(json['answer']),
      analysis: _strOrNull(json['analysis']),
      difficulty: _strOrNull(json['difficulty']),
      isSubjective: json['is_subjective'] == true,
      isMine: json['is_mine'] == true,
      hasAnswer: json['has_answer'] == true,
    );
  }
}

/// 选项。
class PracticeOption {
  const PracticeOption({required this.key, required this.text});

  final String key;
  final String text;
}

/// 提交一次练习后的服务端统计。
class PracticeSubmitResult {
  const PracticeSubmitResult({
    required this.sessionId,
    required this.total,
    required this.correct,
    required this.wrong,
    required this.unjudged,
    required this.accuracy,
    this.createdAt,
  });

  final String sessionId;
  final int total;
  final int correct;
  final int wrong;

  /// 没有标准答案、用户还没自评的题数。
  final int unjudged;

  /// 正确率（百分比，一位小数）。
  final double accuracy;
  final DateTime? createdAt;
}

/// 练习历史里的一条。
class PracticeSessionSummary {
  const PracticeSessionSummary({
    required this.id,
    required this.total,
    required this.correct,
    required this.wrong,
    required this.accuracy,
    this.subjectId,
    this.knowledgeNodeId,
    this.source,
    this.createdAt,
  });

  final String id;
  final String? subjectId;
  final String? knowledgeNodeId;
  final String? source;
  final int total;
  final int correct;
  final int wrong;
  final double accuracy;
  final DateTime? createdAt;
}

/// 一次练习里的单题作答（详情口径）。
class PracticeAnswerRecord {
  const PracticeAnswerRecord({
    required this.questionId,
    required this.stem,
    required this.type,
    this.userAnswer,
    this.correctAnswer,
    this.analysis,
    this.isCorrect,
    this.durationMs,
    this.options = const <PracticeOption>[],
    this.isMine = false,
    this.gradeMeta,
  });

  final String questionId;
  final String stem;
  final String type;

  /// 用户选了什么（没作答时为 null）。
  final String? userAnswer;

  /// 标准答案（公共题为 null）。
  final String? correctAnswer;
  final String? analysis;

  /// 对错；null = 没判定（公共题未自评）。
  final bool? isCorrect;
  final int? durationMs;
  final List<PracticeOption> options;

  /// 是否是自己的题。
  final bool isMine;

  /// 判分快照原始值（attempts.grade_meta）。历史读它展示，不重算。
  final Object? gradeMeta;

  bool get isWrong => isCorrect == false;
}

/// 一次练习的详情。
class PracticeSessionDetail {
  const PracticeSessionDetail({
    required this.session,
    required this.answers,
  });

  final PracticeSessionSummary session;
  final List<PracticeAnswerRecord> answers;

  List<PracticeAnswerRecord> get wrongAnswers => answers
      .where((PracticeAnswerRecord a) => a.isCorrect == false)
      .toList(growable: false);

  List<PracticeAnswerRecord> get rightAnswers => answers
      .where((PracticeAnswerRecord a) => a.isCorrect == true)
      .toList(growable: false);

  List<PracticeAnswerRecord> get unjudgedAnswers => answers
      .where((PracticeAnswerRecord a) => a.isCorrect == null)
      .toList(growable: false);
}

/// 一次练习里的单题作答（客户端本地口径）。
///
/// 与服务端返回的 `PracticeAnswerRecord` 结构对齐，但字段更少 ——
/// 提交后立刻就能显示结果，不必再等一次网络往返。
class PracticeLocalAnswer {
  const PracticeLocalAnswer({
    required this.questionId,
    this.userAnswer,
    this.correctAnswer,
    this.isCorrect,
    this.hasAnswer = false,
    this.gradeMeta,
  });

  final String questionId;

  /// 用户选了什么（没作答为 null）。
  final String? userAnswer;

  /// 标准答案（公共题为 null）。
  final String? correctAnswer;

  /// 对错；null = 未判定。
  final bool? isCorrect;

  /// 是否有标准答案（false = 公共题，只能自评）。
  final bool hasAnswer;

  /// 本引擎产出的判分快照（GradeMeta.toJson() 的 Map），提交时随作答一起落库。
  /// null = 未走引擎（理论上不会发生；保留兼容旧调用方）。
  final Map<String, Object?>? gradeMeta;

  bool get isWrong => isCorrect == false;
}

// ── 映射辅助 ────────────────────────────────────────────────────────────────

String _str(Object? v) => v == null ? '' : '$v';

String? _strOrNull(Object? v) {
  final String s = _str(v).trim();
  return s.isEmpty ? null : s;
}
