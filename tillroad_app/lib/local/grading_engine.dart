/// 阶段5 · 本地确定性判分引擎。
///
/// 设计约束（任务锁定，不得自行改变判分语义）：
///   · 纯本地、确定性、零运行时 AI / 模糊判定、零网络、零新依赖。
///   · 不依赖 Flutter / sqflite —— 本文件只依赖 dart:core / dart:convert，
///     便于直接单元测试，也保证判分结果可复现。
///   · 输入是题型 + 题干 + 标准答案 + 用户答案 + 可选 answer_spec；
///     输出 isCorrect（null = 回退自评）+ k/n 命中 + grade_meta 快照。
///
/// 判分口径见各函数注释；归一化顺序严格按任务书：
///   trim → 全角转半角 → 小写 → 折叠空白 → 去首尾标点/书名号/引号
///   → 统一 一/—/–/- → 数字单位等价。
library;

import 'dart:convert';

/// rubric 缺省命中率阈值。
const double kDefaultPassRatio = 0.8;

// ───────────────────────────── 归一化 ─────────────────────────────

/// 首尾要剥掉的标点 / 书名号 / 引号集合（全半角都列，全角已在前面折半）。
const Set<String> _kEdgeChars = <String>{
  '.', ',', ';', ':', '!', '?', '-', "'", '"',
  '、', '，', '；', '：', '。', '！', '？', '…', '·',
  '“', '”', '‘', '’', '「', '」', '『', '』',
  '《', '》', '〈', '〉', '（', '）', '【', '】',
  '(', ')', '[', ']', '{', '}', '<', '>',
};

/// 单空内列举项 / 选项集合的分隔符。
final RegExp _kListSep = RegExp(r'[,，、;；/／|]+');

/// 题干里的空位标记（全/半角括号含空白，或连续下划线）。
final RegExp _kBlankMarker = RegExp(r'（\s*）|\(\s*\)|_{2,}|＿{2,}');

/// 统一为 '-' 的各种「一/破折号/连接号」。注意 U+4E00 是汉字「一」，
/// 任务书明确要求与破折号统一，故一并纳入。
final RegExp _kDashLike = RegExp(r'[\u4E00\u2014\u2013\u2015\uFF0D\u30FC]');

/// 把一段答案文本归一化到可比较形式。纯函数、无副作用。
String normalizeGradeText(String s) {
  String t = s.trim();

  // 1) 全角 → 半角（FF01–FF5E 减 0xFEE0；全角空格 3000 → 普通空格）。
  final StringBuffer buf = StringBuffer();
  for (final int rune in t.runes) {
    if (rune == 0x3000) {
      buf.writeCharCode(0x20);
    } else if (rune >= 0xFF01 && rune <= 0xFF5E) {
      buf.writeCharCode(rune - 0xFEE0);
    } else {
      buf.writeCharCode(rune);
    }
  }
  t = buf.toString();

  // 2) 小写。
  t = t.toLowerCase();

  // 3) 折叠空白。
  t = t.replaceAll(RegExp(r'\s+'), ' ').trim();

  // 4) 去首尾标点 / 书名号 / 引号（反复剥，直到两端都不是边缘字符）。
  while (t.isNotEmpty && _kEdgeChars.contains(t[0])) {
    t = t.substring(1);
  }
  while (t.isNotEmpty && _kEdgeChars.contains(t[t.length - 1])) {
    t = t.substring(0, t.length - 1);
  }

  // 5) 统一 一/—/–/- → '-'。
  t = t.replaceAll(_kDashLike, '-');

  // 6) 数字单位等价：70周年纪念日 ≈ 70周年（去掉「纪念日」冗余后缀）。
  t = t.replaceAll('周年纪念日', '周年');

  return t.trim();
}

// ───────────────────────────── 规格模型 ─────────────────────────────

Map<String, Object?> _asMap(Object? raw) {
  if (raw is Map<String, Object?>) return raw;
  if (raw is Map) return raw.cast<String, Object?>();
  return const <String, Object?>{};
}

List<String> _stringList(Object? raw) {
  if (raw is List) {
    return raw
        .map((Object? e) => e?.toString() ?? '')
        .where((String s) => s.isNotEmpty)
        .toList(growable: false);
  }
  return const <String>[];
}

bool _asBool(Object? raw, {bool fallback = false}) {
  if (raw is bool) return raw;
  if (raw is int) return raw != 0;
  if (raw is String) {
    if (raw == 'true' || raw == '1') return true;
    if (raw == 'false' || raw == '0') return false;
  }
  return fallback;
}

/// 单个填空位的判分规格。
class BlankSpec {
  const BlankSpec({
    required this.canonical,
    this.accept = const <String>[],
    this.tokens = const <String>[],
    this.unorderedItems = false,
  });

  final String canonical;
  final List<String> accept;
  final List<String> tokens;
  final bool unorderedItems;

  factory BlankSpec.fromJson(Object? raw) {
    final Map<String, Object?> m = _asMap(raw);
    return BlankSpec(
      canonical: (m['canonical'] ?? m['answer'] ?? '').toString(),
      accept: _stringList(m['accept']),
      tokens: _stringList(m['tokens']),
      unorderedItems: _asBool(m['unordered_items']),
    );
  }

  Map<String, Object?> toJson() => <String, Object?>{
        'canonical': canonical,
        'accept': accept,
        'tokens': tokens,
        'unordered_items': unorderedItems,
      };
}

/// rubric 里的一个要点。
class RubricPoint {
  const RubricPoint({
    required this.key,
    this.tokens = const <String>[],
    this.required = false,
  });

  final String key;
  final List<String> tokens;
  final bool required;

  factory RubricPoint.fromJson(Object? raw) {
    final Map<String, Object?> m = _asMap(raw);
    return RubricPoint(
      key: (m['key'] ?? '').toString(),
      tokens: _stringList(m['tokens']),
      required: _asBool(m['required']),
    );
  }

  Map<String, Object?> toJson() => <String, Object?>{
        'key': key,
        'tokens': tokens,
        'required': required,
      };
}

/// 简答题的 rubric（要点 + 命中率阈值）。
class RubricSpec {
  const RubricSpec({
    this.points = const <RubricPoint>[],
    this.passRatio = kDefaultPassRatio,
  });

  final List<RubricPoint> points;
  final double passRatio;

  factory RubricSpec.fromJson(Object? raw) {
    final Map<String, Object?> m = _asMap(raw);
    final Object? pointsRaw = m['points'];
    final List<RubricPoint> points = pointsRaw is List
        ? pointsRaw.map(RubricPoint.fromJson).toList(growable: false)
        : const <RubricPoint>[];
    final double ratio;
    final Object? r = m['pass_ratio'];
    if (r is num) {
      ratio = r.toDouble();
    } else if (r is String) {
      ratio = double.tryParse(r) ?? kDefaultPassRatio;
    } else {
      ratio = kDefaultPassRatio;
    }
    return RubricSpec(points: points, passRatio: ratio);
  }

  Map<String, Object?> toJson() => <String, Object?>{
        'points': points.map((RubricPoint p) => p.toJson()).toList(),
        'pass_ratio': passRatio,
      };
}

/// 一道题的完整判分规格，落在 questions.answer_spec。
class AnswerSpec {
  const AnswerSpec({
    this.answerMode = 'subjective',
    this.blanks = const <BlankSpec>[],
    this.blanksUnordered = false,
    this.rubric,
    this.reviewStatus = 'pending',
  });

  /// objective = 可自动判分；subjective = 自评。
  final String answerMode;
  final List<BlankSpec> blanks;
  final bool blanksUnordered;
  final RubricSpec? rubric;
  final String reviewStatus;

  bool get approved => reviewStatus == 'approved';
  bool get isObjective => answerMode == 'objective';

  factory AnswerSpec.fromJson(Object? raw) {
    final Map<String, Object?> m = _asMap(raw);
    final Object? blanksRaw = m['blanks'];
    final List<BlankSpec> blanks = blanksRaw is List
        ? blanksRaw.map(BlankSpec.fromJson).toList(growable: false)
        : const <BlankSpec>[];
    final Object? rubricRaw = m['rubric'];
    return AnswerSpec(
      answerMode: (m['answer_mode'] ?? 'subjective').toString(),
      blanks: blanks,
      blanksUnordered: _asBool(m['blanks_unordered']),
      rubric: rubricRaw == null ? null : RubricSpec.fromJson(rubricRaw),
      reviewStatus: (m['review_status'] ?? 'pending').toString(),
    );
  }

  Map<String, Object?> toJson() => <String, Object?>{
        'answer_mode': answerMode,
        'blanks': blanks.map((BlankSpec b) => b.toJson()).toList(),
        'blanks_unordered': blanksUnordered,
        if (rubric != null) 'rubric': rubric!.toJson(),
        'review_status': reviewStatus,
      };

  /// 规格指纹：规格内容变了指纹就变，用于判定历史 grade_meta 是否仍可信。
  String get fingerprint {
    final String canonical = jsonEncode(toJson());
    int h = 0x811c9dc5;
    for (final int code in canonical.codeUnits) {
      h ^= code;
      h = (h * 0x01000193) & 0xFFFFFFFF;
    }
    return h.toRadixString(16).padLeft(8, '0');
  }
}

/// 从 questions.answer_spec 的原始值（已解析的 Map 或 JSON 串）构造规格。
AnswerSpec? parseAnswerSpec(Object? raw) {
  if (raw == null) return null;
  Object? value = raw;
  if (value is String) {
    if (value.trim().isEmpty) return null;
    try {
      value = jsonDecode(value);
    } catch (_) {
      return null;
    }
  }
  final Map<String, Object?> m = _asMap(value);
  if (m.isEmpty) return null;
  return AnswerSpec.fromJson(m);
}

// ───────────────────────────── grade_meta 模型 ─────────────────────────────

class BlankGrade {
  const BlankGrade({required this.hit, this.expected = '', this.actual = ''});

  final bool hit;
  final String expected;
  final String actual;

  factory BlankGrade.fromJson(Object? raw) {
    final Map<String, Object?> m = _asMap(raw);
    return BlankGrade(
      hit: _asBool(m['hit']),
      expected: (m['expected'] ?? '').toString(),
      actual: (m['actual'] ?? '').toString(),
    );
  }

  Map<String, Object?> toJson() => <String, Object?>{
        'hit': hit,
        'expected': expected,
        'actual': actual,
      };
}

class PointGrade {
  const PointGrade({required this.key, required this.hit});

  final String key;
  final bool hit;

  factory PointGrade.fromJson(Object? raw) {
    final Map<String, Object?> m = _asMap(raw);
    return PointGrade(
      key: (m['key'] ?? '').toString(),
      hit: _asBool(m['hit']),
    );
  }

  Map<String, Object?> toJson() => <String, Object?>{'key': key, 'hit': hit};
}

/// 落在 attempts.grade_meta 的判分快照。历史读它、**不实时重算**，
/// 因此 spec 变更不会改写历史判定。
class GradeMeta {
  const GradeMeta({
    required this.gradedBy,
    this.blanks = const <BlankGrade>[],
    this.points = const <PointGrade>[],
    this.specFingerprint = '',
    this.gradedAt = '',
  });

  /// auto = 引擎自动判分；manual = 用户逐空/逐要点人工改判。
  final String gradedBy;
  final List<BlankGrade> blanks;
  final List<PointGrade> points;
  final String specFingerprint;
  final String gradedAt;

  factory GradeMeta.fromJson(Object? raw) {
    final Map<String, Object?> m = _asMap(raw);
    final Object? blanksRaw = m['blanks'];
    final Object? pointsRaw = m['points'];
    return GradeMeta(
      gradedBy: (m['graded_by'] ?? 'auto').toString(),
      blanks: blanksRaw is List
          ? blanksRaw.map(BlankGrade.fromJson).toList(growable: false)
          : const <BlankGrade>[],
      points: pointsRaw is List
          ? pointsRaw.map(PointGrade.fromJson).toList(growable: false)
          : const <PointGrade>[],
      specFingerprint: (m['spec_fingerprint'] ?? '').toString(),
      gradedAt: (m['graded_at'] ?? '').toString(),
    );
  }

  Map<String, Object?> toJson() => <String, Object?>{
        'graded_by': gradedBy,
        'blanks': blanks.map((BlankGrade b) => b.toJson()).toList(),
        'points': points.map((PointGrade p) => p.toJson()).toList(),
        'spec_fingerprint': specFingerprint,
        'graded_at': gradedAt,
      };
}

GradeMeta? parseGradeMeta(Object? raw) {
  if (raw == null) return null;
  Object? value = raw;
  if (value is String) {
    if (value.trim().isEmpty) return null;
    try {
      value = jsonDecode(value);
    } catch (_) {
      return null;
    }
  }
  final Map<String, Object?> m = _asMap(value);
  if (m.isEmpty) return null;
  return GradeMeta.fromJson(m);
}

// ───────────────────────────── 判分结果 ─────────────────────────────

class GradeResult {
  const GradeResult({
    required this.isCorrect,
    required this.meta,
    this.hit = 0,
    this.total = 0,
    this.hint = '',
  });

  /// null = 回退自评（无标准答案 / 主观题 / 规格未审核）。
  final bool? isCorrect;
  final GradeMeta meta;

  /// k/n 命中（用于 UI 显示「k/n 命中」）。
  final int hit;
  final int total;
  final String hint;

  bool get isAuto => meta.gradedBy == 'auto';
  bool get isManual => meta.gradedBy == 'manual';
}

// ───────────────────────────── 匹配原语 ─────────────────────────────

List<String> _listItems(String s) => s
    .split(_kListSep)
    .map(normalizeGradeText)
    .where((String x) => x.isNotEmpty)
    .toList();

bool _setEqual(List<String> a, List<String> b) {
  final Set<String> sa = a.toSet();
  final Set<String> sb = b.toSet();
  if (sa.length != sb.length) return false;
  return sa.every(sb.contains);
}

/// 多选题：抽取选项集合（忽略顺序 / 大小写 / 分隔符）。
/// 连续 ASCII 字母（如 "AB"）拆成单字母；中文词按分隔符切。
List<String> _optionTokens(String s) {
  final String n = normalizeGradeText(s);
  final List<String> out = <String>[];
  for (final String part in n.split(_kListSep)) {
    if (part.isEmpty) continue;
    if (RegExp(r'^[a-z0-9]+$').hasMatch(part)) {
      out.addAll(part.split(''));
    } else {
      out.add(part);
    }
  }
  return out;
}

/// 单个候选答案匹配：精确 → 列举项无序集合 → 失败。
bool _matchCandidate(String user, String candidate, bool unordered) {
  final String nu = normalizeGradeText(user);
  final String nc = normalizeGradeText(candidate);
  if (nu.isEmpty || nc.isEmpty) return false;
  if (nu == nc) return true;
  if (unordered || _kListSep.hasMatch(nc) || _kListSep.hasMatch(nu)) {
    return _setEqual(_listItems(nu), _listItems(nc));
  }
  return false;
}

/// tokens 全包含：规格里每个 token 归一化后都要出现在用户答案里。
bool _containsAllTokens(String user, List<String> tokens) {
  if (tokens.isEmpty) return false;
  final String nu = normalizeGradeText(user);
  return tokens.every((String t) {
    final String nt = normalizeGradeText(t);
    return nt.isNotEmpty && nu.contains(nt);
  });
}

/// 判断某个空是否命中：canonical/accept 精确（含列举无序）→ tokens 全包含 → 错。
bool _blankHit(String user, BlankSpec spec) {
  if (_matchCandidate(user, spec.canonical, spec.unorderedItems)) return true;
  for (final String alt in spec.accept) {
    if (_matchCandidate(user, alt, spec.unorderedItems)) return true;
  }
  if (_containsAllTokens(user, spec.tokens)) return true;
  return false;
}

// ───────────────────────────── 主判分入口 ─────────────────────────────

GradeResult _selfResult(bool? selfJudged, {String fingerprint = ''}) {
  return GradeResult(
    isCorrect: selfJudged,
    meta: GradeMeta(
      gradedBy: 'manual',
      specFingerprint: fingerprint,
    ),
    hint: selfJudged == null ? '未判定 / 自评' : (selfJudged ? '自评：答对' : '自评：答错'),
  );
}

GradeResult _allBlankResult({
  required List<BlankGrade> grades,
  required bool correct,
  required String fingerprint,
  required String gradedAt,
}) {
  final int hit = grades.where((BlankGrade g) => g.hit).length;
  return GradeResult(
    isCorrect: correct,
    meta: GradeMeta(
      gradedBy: 'auto',
      blanks: grades,
      specFingerprint: fingerprint,
      gradedAt: gradedAt,
    ),
    hit: hit,
    total: grades.length,
    hint: '$hit/${grades.length} 命中',
  );
}

/// 题干里空位个数。
int countBlankMarkers(String stem) =>
    _kBlankMarker.allMatches(stem).length;

/// 拆分用户多空答案：优先按 '|'，数量不符时退化按空白拆。
List<String> _splitUserBlanks(String user, int count) {
  List<String> parts = user.split('|');
  if (parts.length != count && user.contains(RegExp(r'\s'))) {
    final List<String> bySpace =
        user.split(RegExp(r'\s+')).where((String s) => s.isNotEmpty).toList();
    if (bySpace.length == count) parts = bySpace;
  }
  return List<String>.generate(
    count,
    (int i) => i < parts.length ? parts[i] : '',
    growable: false,
  );
}

/// 填空判分。
GradeResult _gradeFill({
  required String stem,
  required String answer,
  required String userAnswer,
  AnswerSpec? spec,
  required String fingerprint,
  required String gradedAt,
  bool? selfJudged,
}) {
  final int markerCount = countBlankMarkers(stem);
  final List<String> expectedParts = answer.split('|');
  final bool multiBlank =
      markerCount > 1 && markerCount == expectedParts.length;

  // 规格未审核 / 无规格且无答案 → 自评。
  final bool hasUsableSpec = spec != null && spec.blanks.isNotEmpty;
  if (spec != null && !spec.approved) {
    return _selfResult(selfJudged, fingerprint: fingerprint);
  }

  if (!multiBlank) {
    // 单输入框：直接比对整串答案（兜底也走这条路）。
    final BlankSpec effective = hasUsableSpec
        ? spec.blanks.first
        : BlankSpec(canonical: answer);
    final bool hit = _blankHit(userAnswer, effective);
    return _allBlankResult(
      grades: <BlankGrade>[
        BlankGrade(hit: hit, expected: effective.canonical, actual: userAnswer),
      ],
      correct: hit,
      fingerprint: fingerprint,
      gradedAt: gradedAt,
    );
  }

  // 多空：默认按位置；blanks_unordered==true 按多重集匹配。
  final List<String> userParts = _splitUserBlanks(userAnswer, markerCount);
  final List<BlankSpec> specs = <BlankSpec>[];
  for (int i = 0; i < markerCount; i++) {
    if (hasUsableSpec && i < spec.blanks.length) {
      specs.add(spec.blanks[i]);
    } else {
      specs.add(BlankSpec(canonical: expectedParts[i]));
    }
  }

  final List<BlankGrade> grades = <BlankGrade>[];
  final bool unordered = spec?.blanksUnordered ?? false;
  if (unordered) {
    final List<bool> used = List<bool>.filled(markerCount, false);
    for (int i = 0; i < markerCount; i++) {
      bool hit = false;
      int matchedAt = -1;
      for (int j = 0; j < markerCount; j++) {
        if (used[j]) continue;
        if (_blankHit(userParts[j], specs[i])) {
          hit = true;
          matchedAt = j;
          break;
        }
      }
      if (matchedAt >= 0) used[matchedAt] = true;
      grades.add(
        BlankGrade(
          hit: hit,
          expected: specs[i].canonical,
          actual: matchedAt >= 0 ? userParts[matchedAt] : (i < userParts.length ? userParts[i] : ''),
        ),
      );
    }
  } else {
    for (int i = 0; i < markerCount; i++) {
      final bool hit = _blankHit(userParts[i], specs[i]);
      grades.add(
        BlankGrade(
          hit: hit,
          expected: specs[i].canonical,
          actual: userParts[i],
        ),
      );
    }
  }

  // 方案甲：整题正确 = 所有空命中。
  final bool correct = grades.every((BlankGrade g) => g.hit);
  return _allBlankResult(
    grades: grades,
    correct: correct,
    fingerprint: fingerprint,
    gradedAt: gradedAt,
  );
}

/// 简答题判分（objective + 已审核 rubric 才自动判，否则自评）。
GradeResult _gradeShortAnswer({
  required String userAnswer,
  AnswerSpec? spec,
  required String fingerprint,
  required String gradedAt,
  bool? selfJudged,
}) {
  final RubricSpec? rubric = spec?.rubric;
  if (spec == null || !spec.approved || !spec.isObjective ||
      rubric == null || rubric.points.isEmpty) {
    return _selfResult(selfJudged, fingerprint: fingerprint);
  }

  final List<PointGrade> grades = <PointGrade>[];
  for (final RubricPoint p in rubric.points) {
    final bool hit = _containsAllTokens(userAnswer, p.tokens);
    grades.add(PointGrade(key: p.key, hit: hit));
  }

  final int hit = grades.where((PointGrade p) => p.hit).length;
  final int total = grades.length;
  final double ratio = total == 0 ? 0 : hit / total;

  // required 全中 且 命中率 ≥ pass_ratio；多写不扣分（只做包含检查）。
  final bool requiredAllHit = rubric.points
      .where((RubricPoint p) => p.required)
      .every((RubricPoint p) => grades.any(
            (PointGrade g) => g.key == p.key && g.hit,
          ));
  final bool correct = requiredAllHit && ratio >= rubric.passRatio;

  return GradeResult(
    isCorrect: correct,
    meta: GradeMeta(
      gradedBy: 'auto',
      points: grades,
      specFingerprint: fingerprint,
      gradedAt: gradedAt,
    ),
    hit: hit,
    total: total,
    hint: '$hit/$total 要点（${(ratio * 100).round()}%）',
  );
}

/// 主判分入口。
///
/// [type] 题型（choice/multi/judge/fill/short_answer/...）。
/// [stem] 题干（用于数空位）。[answer] 标准答案（可空 = 公共题）。
/// [userAnswer] 用户答案。[spec] 解析后的判分规格（可空）。
/// [selfJudged] 无标准答案时的用户自评结果（true/false/null）。
/// [now] 判分时刻，留作 grade_meta.graded_at；测试可传固定值。
GradeResult gradeQuestion({
  required String type,
  required String stem,
  String? answer,
  required String userAnswer,
  AnswerSpec? spec,
  bool? selfJudged,
  DateTime? now,
}) {
  final String gradedAt = (now ?? DateTime.now()).toIso8601String();
  final String fingerprint = spec?.fingerprint ?? '';
  final bool hasAnswer = (answer ?? '').trim().isNotEmpty;

  // 规格存在但未审核 → 一律不启用自动判分，回退自评。
  if (spec != null && !spec.approved) {
    return _selfResult(selfJudged, fingerprint: fingerprint);
  }

  switch (type) {
    case 'multi':
      if (!hasAnswer) return _selfResult(selfJudged, fingerprint: fingerprint);
      final bool hit = _setEqual(_optionTokens(answer!), _optionTokens(userAnswer));
      final List<BlankGrade> grades = <BlankGrade>[
        BlankGrade(hit: hit, expected: answer, actual: userAnswer),
      ];
      return _allBlankResult(
        grades: grades,
        correct: hit,
        fingerprint: fingerprint,
        gradedAt: gradedAt,
      );

    case 'fill':
      if (!hasAnswer && (spec == null || spec.blanks.isEmpty)) {
        return _selfResult(selfJudged, fingerprint: fingerprint);
      }
      return _gradeFill(
        stem: stem,
        answer: answer ?? '',
        userAnswer: userAnswer,
        spec: spec,
        fingerprint: fingerprint,
        gradedAt: gradedAt,
        selfJudged: selfJudged,
      );

    case 'short_answer':
      return _gradeShortAnswer(
        userAnswer: userAnswer,
        spec: spec,
        fingerprint: fingerprint,
        gradedAt: gradedAt,
        selfJudged: selfJudged,
      );

    default:
      // choice / judge / 其它：归一化后整串精确匹配；无答案则自评。
      if (!hasAnswer) return _selfResult(selfJudged, fingerprint: fingerprint);
      final bool hit = normalizeGradeText(answer!) == normalizeGradeText(userAnswer);
      final List<BlankGrade> grades = <BlankGrade>[
        BlankGrade(hit: hit, expected: answer, actual: userAnswer),
      ];
      return _allBlankResult(
        grades: grades,
        correct: hit,
        fingerprint: fingerprint,
        gradedAt: gradedAt,
      );
  }
}

// ───────────────────────────── 人工改判 ─────────────────────────────

/// 人工改判：按新的逐空 / 逐要点命中标志重算整题 is_correct，
/// 产出 graded_by=manual 的 grade_meta 快照。
///
/// [base] 原始判分结果（提供 expected/actual 与 fingerprint）。
/// [blankHits] 填空/多选：逐空新命中标志；[pointHits] 简答：逐要点新命中标志。
/// [type] / [spec] 用于按题型套用「全空命中」「required 全中 + 阈值」口径。
GradeResult applyManualHits({
  required GradeResult base,
  required String type,
  AnswerSpec? spec,
  List<bool>? blankHits,
  List<bool>? pointHits,
  DateTime? now,
}) {
  final String gradedAt = (now ?? DateTime.now()).toIso8601String();

  if (type == 'short_answer') {
    final List<PointGrade> current = base.meta.points;
    final List<PointGrade> next = <PointGrade>[];
    for (int i = 0; i < current.length; i++) {
      next.add(
        PointGrade(
          key: current[i].key,
          hit: i < (pointHits?.length ?? 0) ? pointHits![i] : current[i].hit,
        ),
      );
    }
    final int hit = next.where((PointGrade p) => p.hit).length;
    final int total = next.length;
    final double ratio = total == 0 ? 0 : hit / total;
    final RubricSpec? rubric = spec?.rubric;
    final bool requiredAllHit = rubric == null
        ? false
        : rubric.points
            .where((RubricPoint p) => p.required)
            .every((RubricPoint p) => next.any((PointGrade g) => g.key == p.key && g.hit));
    final double passRatio = rubric?.passRatio ?? kDefaultPassRatio;
    final bool correct = requiredAllHit && ratio >= passRatio;
    return GradeResult(
      isCorrect: correct,
      meta: GradeMeta(
        gradedBy: 'manual',
        points: next,
        specFingerprint: base.meta.specFingerprint,
        gradedAt: gradedAt,
      ),
      hit: hit,
      total: total,
      hint: '$hit/$total 要点（人工改判）',
    );
  }

  // 填空 / 多选 / 其它：逐空命中 → 全部命中才判对。
  final List<BlankGrade> current = base.meta.blanks;
  final List<BlankGrade> next = <BlankGrade>[];
  for (int i = 0; i < current.length; i++) {
    next.add(
      BlankGrade(
        hit: i < (blankHits?.length ?? 0) ? blankHits![i] : current[i].hit,
        expected: current[i].expected,
        actual: current[i].actual,
      ),
    );
  }
  final int hit = next.where((BlankGrade g) => g.hit).length;
  final bool correct = next.isNotEmpty && next.every((BlankGrade g) => g.hit);
  return GradeResult(
    isCorrect: correct,
    meta: GradeMeta(
      gradedBy: 'manual',
      blanks: next,
      specFingerprint: base.meta.specFingerprint,
      gradedAt: gradedAt,
    ),
    hit: hit,
    total: next.length,
    hint: '$hit/${next.length} 命中（人工改判）',
  );
}

/// 从 grade_meta 恢复出只读展示用的判定（历史详情用；不重算）。
RestoredVerdict restoreVerdict(Object? rawGradeMeta) {
  final GradeMeta? meta = parseGradeMeta(rawGradeMeta);
  if (meta == null) {
    return const RestoredVerdict(isCorrect: null, meta: null, display: '未判定');
  }
  final int hit = meta.blanks.where((BlankGrade b) => b.hit).length +
      meta.points.where((PointGrade p) => p.hit).length;
  final int total = meta.blanks.length + meta.points.length;
  // 历史判定直接以快照为准：这里不再看 spec、不再重算。
  // is_correct 由调用方从 attempts 列水合；此处仅提供命中展示。
  return RestoredVerdict(
    isCorrect: null,
    meta: meta,
    display: total == 0
        ? (meta.gradedBy == 'manual' ? '人工判定' : '自动判定')
        : '$hit/$total 命中${meta.gradedBy == 'manual' ? '（人工）' : ''}',
  );
}

/// 历史快照的只读视图（isCorrect 仍由 attempts.is_correct 水合，
/// 这里只携带 grade_meta 与命中文案，明确「不实时重算」）。
class RestoredVerdict {
  const RestoredVerdict({
    required this.isCorrect,
    required this.meta,
    required this.display,
  });

  final bool? isCorrect;
  final GradeMeta? meta;
  final String display;
}
