// 手动建题 / 编辑题目页（m23700 FE-02）。
//
// ── 为什么建题与编辑共用一页 ────────────────────────────────────────────
// 两边的字段完全一样（题型 / 题干 / 选项 / 答案 / 解析 / 难度 / 标签 / 科目 / 考点），
// 只有「提交时是本地 insert 还是 update」不同。拆成两页会让同一套表单维护两遍，
// 迟早出现「建题页能填的字段编辑页不能填」的漂移。
//
// ── 为什么选项要单独编辑而不是塞进一个 TextField ────────────────────────
// 后端 `questions.options` 是 jsonb，形状统一为 `[{key, text}]`（m23700 后端
// `normalizeOptions` 做的归一）。如果前端发 `['A. xxx']` 这样的字符串数组，
// 同一道题从「导入」和「手动录入」进去形状会不一样，答案解析要写两套。
// 所以这里让用户按「A / B / C」逐条填，key 由前端给出，不让用户操心。
//
// ── 版本号 ──────────────────────────────────────────────────────────────
// 编辑时保留本地行的 version 并 +1；本地写不再产生云端 409。这条基线仍
// 供后续同步对账使用。

import 'dart:convert';

import 'package:flutter/cupertino.dart';

import '../local/local.dart'
    show
        LocalDb,
        LocalQuestion,
        LocalQuestionOption,
        QuestionDao,
        kLocalDataRevision,
        loadExamProfiles,
        loadKnowledgeNodes,
        loadPracticeSubjects,
        newLocalId,
        nowIso,
        questionContentHash;
import '../api/question_api.dart' show QuestionDetail, QuestionOption;
import '../config/api_config.dart';
import '../theme/app_theme.dart';
import '../widgets/form_field.dart';
import '../local/grading_engine.dart'
    show AnswerSpec, BlankSpec, RubricPoint, kDefaultPassRatio, parseAnswerSpec;

/// 可选题型（与后端 `QUESTION_TYPES` 同口径）。
const List<String> kQuestionTypeOptions = <String>[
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

/// 题型中文名。
const Map<String, String> kQuestionTypeLabels = <String, String>{
  'choice': '单选题',
  'multi': '多选题',
  'judge': '判断题',
  'fill': '填空题',
  'calculation': '计算题',
  'short_answer': '简答题',
  'subjective': '主观题',
  'essay': '论述题',
  'material': '材料题',
};

/// 可选难度（与后端 `DIFFICULTIES` 同口径）。
const List<String> kQuestionDifficultyOptions = <String>[
  'easy',
  'medium',
  'hard',
];

/// 难度中文名。
const Map<String, String> kQuestionDifficultyLabels = <String, String>{
  'easy': '简单',
  'medium': '中等',
  'hard': '困难',
};

/// 需要选项的题型（其余题型不显示选项编辑区）。
const Set<String> kTypesWithOptions = <String>{
  'choice',
  'multi',
  'judge',
  'calculation',
};

class QuestionEditPage extends StatefulWidget {
  const QuestionEditPage({super.key, this.existing});

  /// 传 null = 手动建题；传一道题 = 编辑它。
  final QuestionDetail? existing;

  @override
  State<QuestionEditPage> createState() => _QuestionEditPageState();
}

class _QuestionEditPageState extends State<QuestionEditPage> {
  final TextEditingController _stem = TextEditingController();
  final TextEditingController _answer = TextEditingController();
  final TextEditingController _analysis = TextEditingController();
  final TextEditingController _formula = TextEditingController();
  final TextEditingController _tags = TextEditingController();

  /// 选项编辑器（key + text 两组 controller）。
  List<_OptionDraft> _options = <_OptionDraft>[];

  String _type = 'choice';
  String _difficulty = '';
  bool _isSubjective = false;

  String _subjectId = '';
  String _knowledgeNodeId = '';

  List<Map<String, Object?>> _profiles = const <Map<String, Object?>>[];
  List<Map<String, Object?>> _nodes = const <Map<String, Object?>>[];

  bool _loading = true;
  bool _busy = false;
  String? _bannerError;
  final Map<String, String> _errors = <String, String>{};

  /// 编辑模式的原始 version（乐观锁基准）。
  int _version = 1;

  // ── 阶段5：判分规格（高级编辑器）────────────────────────────────────────
  String _answerMode = 'subjective';
  List<_BlankDraft> _blanks = <_BlankDraft>[];
  bool _blanksUnordered = false;
  List<_PointDraft> _rubricPoints = <_PointDraft>[];
  double _passRatio = kDefaultPassRatio;
  String _reviewStatus = 'pending';
  final TextEditingController _passRatioController = TextEditingController(
    text: '$kDefaultPassRatio',
  );
  bool _specExpanded = false;

  static const TextStyle _specLabelStyle = TextStyle(
    fontFamily: kFontFamily,
    fontSize: 13,
    fontWeight: FontWeight.w600,
    color: AppColors.label,
  );
  static const TextStyle _specHintStyle = TextStyle(
    fontFamily: kFontFamily,
    fontSize: 12,
    color: AppColors.tertiaryLabel,
  );

  bool get _isEditing => widget.existing != null;

  @override
  void initState() {
    super.initState();
    final QuestionDetail? existing = widget.existing;
    if (existing != null) {
      _version = existing.version;
      _type = existing.type.isEmpty ? 'choice' : existing.type;
      _difficulty = existing.difficulty;
      _isSubjective = existing.looksSubjective;
      _subjectId = existing.subjectId;
      _knowledgeNodeId = existing.knowledgeNodeId;
      _stem.text = existing.stem;
      _answer.text = existing.answer;
      _analysis.text = existing.analysis;
      _formula.text = existing.formulaText;
      _tags.text = existing.tags.join('、');
      _options = existing.options
          .map((QuestionOption o) => _OptionDraft(key: o.key, text: o.text))
          .toList();
      // QuestionDetail 目前不带 answer_spec；先按兼容方式尝试读取，
      // 真正的回填在 _load() 里从本地行补上（避免编辑保存时清空已有规格）。
      Object? rawSpec;
      try {
        rawSpec = (existing as dynamic).answerSpec;
      } catch (_) {
        rawSpec = null;
      }
      _fillAnswerSpec(parseAnswerSpec(rawSpec));
    }
    _load();
  }

  @override
  void dispose() {
    _stem.dispose();
    _answer.dispose();
    _analysis.dispose();
    _formula.dispose();
    _tags.dispose();
    for (final _OptionDraft o in _options) {
      o.dispose();
    }
    for (final _BlankDraft b in _blanks) {
      b.dispose();
    }
    for (final _PointDraft p in _rubricPoints) {
      p.dispose();
    }
    _passRatioController.dispose();
    super.dispose();
  }

  Future<void> _load() async {
    try {
      if (_isEditing) {
        // QuestionDetail 不带 answer_spec，只有本地行才有已存的规格。
        // 读不到就保持默认值，绝不让一次无关的编辑把规格抹掉。
        try {
          final db = await LocalDb.instance.database;
          final LocalQuestion? local = await const QuestionDao().getByIdentity(
            db,
            widget.existing!.id,
          );
          if (mounted && local != null) {
            _fillAnswerSpec(parseAnswerSpec(local.answerSpec));
          }
        } catch (_) {
          // 规格读取失败不影响页面其它字段。
        }
      }
      final List<Map<String, Object?>> profiles = await loadExamProfiles(
        kDemoUserId,
      );
      if (!mounted) return;
      setState(() {
        _profiles = profiles;
        _loading = false;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _loading = false;
        _bannerError = '科目列表加载失败：$e';
      });
    }
  }

  Future<void> _pickSubject(String subjectId) async {
    setState(() {
      _subjectId = subjectId;
      _knowledgeNodeId = '';
      _nodes = const <Map<String, Object?>>[];
    });
    if (subjectId.isEmpty) return;
    try {
      final List<Map<String, Object?>> nodes = await loadKnowledgeNodes(
        subjectId,
      );
      if (!mounted) return;
      setState(() => _nodes = nodes);
    } catch (_) {
      // 考点拉不到不影响建题。
    }
  }

  void _addOption() {
    final String key = String.fromCharCode(65 + _options.length);
    setState(
      () => _options = <_OptionDraft>[..._options, _OptionDraft(key: key)],
    );
  }

  void _removeOption(int index) {
    final List<_OptionDraft> next = List<_OptionDraft>.from(_options);
    next.removeAt(index).dispose();
    setState(() => _options = next);
  }

  /// 组装要发给后端的选项（跳过空行；key 由前端给出）。
  List<Map<String, String>> _buildOptions() {
    final List<Map<String, String>> out = <Map<String, String>>[];
    for (final _OptionDraft o in _options) {
      final String text = o.text.text.trim();
      if (text.isEmpty) continue;
      out.add(<String, String>{'key': o.key, 'text': text});
    }
    return out;
  }

  /// 组装标签（顿号 / 逗号 / 空格分隔）。
  List<String> _buildTags() {
    return _tags.text
        .split(RegExp(r'[、,，\s]+'))
        .map((String t) => t.trim())
        .where((String t) => t.isNotEmpty)
        .toList(growable: false);
  }

  // ── 判分规格（阶段5）────────────────────────────────────────────────────

  /// 用解析后的规格回填高级编辑器；null = 没有规格，保持当前默认值。
  void _fillAnswerSpec(AnswerSpec? spec) {
    if (spec == null) return;
    for (final _BlankDraft b in _blanks) {
      b.dispose();
    }
    for (final _PointDraft p in _rubricPoints) {
      p.dispose();
    }
    _answerMode = spec.answerMode;
    _blanks = spec.blanks
        .map(
          (BlankSpec b) => _BlankDraft(
            canonical: b.canonical,
            accept: b.accept,
            tokens: b.tokens,
            unorderedItems: b.unorderedItems,
          ),
        )
        .toList();
    _blanksUnordered = spec.blanksUnordered;
    _rubricPoints = (spec.rubric?.points ?? const <RubricPoint>[])
        .map(
          (RubricPoint p) =>
              _PointDraft(key: p.key, tokens: p.tokens, required: p.required),
        )
        .toList();
    _passRatio = spec.rubric?.passRatio ?? kDefaultPassRatio;
    _passRatioController.text = '$_passRatio';
    _reviewStatus = spec.reviewStatus;
  }

  /// 组装落库的 answer_spec；默认的空主观规格返回空 Map（写 NULL）。
  Map<String, Object?> _buildAnswerSpec() {
    final List<Map<String, Object?>> blanks = _blanks
        .map(
          (_BlankDraft b) => <String, Object?>{
            'canonical': b.canonical,
            'accept': b.accept,
            'tokens': b.tokens,
            'unordered_items': b.unorderedItems,
          },
        )
        .toList();
    final List<Map<String, Object?>> points = _rubricPoints
        .map(
          (_PointDraft p) => <String, Object?>{
            'key': p.key,
            'tokens': p.tokens,
            'required': p.required,
          },
        )
        .toList();

    if (_answerMode == 'subjective' &&
        blanks.isEmpty &&
        points.isEmpty &&
        !_blanksUnordered &&
        _reviewStatus == 'pending' &&
        _passRatio == kDefaultPassRatio) {
      return const <String, Object?>{};
    }

    return <String, Object?>{
      'answer_mode': _answerMode,
      'blanks': blanks,
      'blanks_unordered': _blanksUnordered,
      'rubric': <String, Object?>{'points': points, 'pass_ratio': _passRatio},
      'review_status': _reviewStatus,
    };
  }

  void _addBlank() =>
      setState(() => _blanks = <_BlankDraft>[..._blanks, _BlankDraft()]);

  void _removeBlank(int index) {
    final List<_BlankDraft> next = List<_BlankDraft>.from(_blanks);
    next.removeAt(index).dispose();
    setState(() => _blanks = next);
  }

  void _addPoint() => setState(
    () => _rubricPoints = <_PointDraft>[..._rubricPoints, _PointDraft()],
  );

  void _removePoint(int index) {
    final List<_PointDraft> next = List<_PointDraft>.from(_rubricPoints);
    next.removeAt(index).dispose();
    setState(() => _rubricPoints = next);
  }

  bool _validate() {
    final Map<String, String> errors = <String, String>{};
    if (_stem.text.trim().isEmpty) {
      errors['stem'] = '题干不能为空';
    }
    if (kTypesWithOptions.contains(_type) && _buildOptions().length < 2) {
      errors['options'] = '选择题至少要有两个选项';
    }
    setState(
      () => _errors
        ..clear()
        ..addAll(errors),
    );
    return errors.isEmpty;
  }

  Future<void> _submit() async {
    if (_busy) return;
    if (!_validate()) return;

    setState(() {
      _busy = true;
      _bannerError = null;
    });

    try {
      final List<Map<String, String>> options = _buildOptions();
      final List<String> tags = _buildTags();
      final String stem = _stem.text.trim();
      final String answer = _answer.text.trim();
      final String analysis = _analysis.text.trim();
      final String formula = _formula.text.trim();
      final String? subjectId = _subjectId.isEmpty ? null : _subjectId;
      final String? knowledgeNodeId = _knowledgeNodeId.isEmpty
          ? null
          : _knowledgeNodeId;
      final List<LocalQuestionOption> localOptions = options
          .map(
            (Map<String, String> o) =>
                LocalQuestionOption(key: o['key'] ?? '', text: o['text'] ?? ''),
          )
          .toList(growable: false);
      final String optionsJson = jsonEncode(
        localOptions.map((LocalQuestionOption o) => o.toJson()).toList(),
      );
      final String? tagsJson = tags.isEmpty ? null : jsonEncode(tags);
      final Map<String, Object?> spec = _buildAnswerSpec();

      final db = await LocalDb.instance.database;
      const QuestionDao dao = QuestionDao();

      if (_isEditing) {
        // 展示 id 可能是 server_id 也可能是 local_id，交给 DAO 兼容解析。
        final LocalQuestion? current = await dao.getByIdentity(
          db,
          widget.existing!.id,
        );
        if (current == null) {
          if (!mounted) return;
          setState(() {
            _busy = false;
            _bannerError = '保存失败：本地没有找到这道题，请刷新题库后重试';
          });
          return;
        }
        // updateQuestion 内部强制写 updated_at，且不碰
        // created_at / content_hash（判重身份保持不变）。
        await dao.updateQuestion(db, current.localId, <String, Object?>{
          'type': _type,
          'stem': stem,
          'options': localOptions.isEmpty ? null : optionsJson,
          'answer': answer,
          'analysis': analysis,
          'formula_text': formula,
          'difficulty': _difficulty,
          'tags': tagsJson,
          'is_subjective': _isSubjective ? 1 : 0,
          'subject_id': subjectId,
          'knowledge_node_id': knowledgeNodeId,
          'version': _version + 1,
          'answer_spec': spec.isEmpty ? null : spec,
        });
      } else {
        final String now = nowIso();
        final LocalQuestion question = LocalQuestion(
          localId: newLocalId(),
          userId: kDemoUserId,
          type: _type,
          stem: stem,
          contentHash: questionContentHash(
            stem,
            options: options,
            formula: formula.isEmpty ? null : formula,
          ),
          subjectId: subjectId,
          knowledgeNodeId: knowledgeNodeId,
          options: localOptions,
          answer: answer,
          analysis: analysis,
          formulaText: formula,
          difficulty: _difficulty,
          tags: tags,
          isSubjective: _isSubjective,
          isOfficial: false,
          createdAt: now,
          updatedAt: now,
          version: 1,
          answerSpec: spec,
        );
        await dao.insertQuestion(db, question);
      }
      kLocalDataRevision.value++;
      if (!mounted) return;
      Navigator.of(context).pop(true);
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _busy = false;
        _bannerError = '保存失败：$e';
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    return FormScaffold(
      title: _isEditing ? '编辑题目' : '手动建题',
      trailing: CupertinoButton(
        padding: EdgeInsets.zero,
        minimumSize: Size.zero,
        onPressed: _busy ? null : _submit,
        child: Text(
          '保存',
          style: TextStyle(
            fontFamily: kFontFamily,
            fontSize: 17,
            fontWeight: FontWeight.w600,
            color: _busy ? AppColors.tertiaryLabel : AppColors.accent,
          ),
        ),
      ),
      children: <Widget>[
        if (_bannerError != null)
          FormErrorBanner(
            message: _bannerError!,
            actionLabel: '重试',
            onAction: _submit,
          ),
        FormFieldGroup(
          label: '题型',
          required: true,
          error: _errors['type'],
          hint: '决定后面要不要填选项',
          child: FormChipGroup(
            options: kQuestionTypeOptions,
            selected: _type,
            labelOf: (String v) => kQuestionTypeLabels[v] ?? v,
            onChanged: (String v) => setState(() {
              _type = v;
              _errors.remove('type');
              // 主观题类不需要选项，切过去时清掉已有选项，避免留下无意义的行。
              if (!kTypesWithOptions.contains(v) && _options.isNotEmpty) {
                for (final _OptionDraft o in _options) {
                  o.dispose();
                }
                _options = <_OptionDraft>[];
              }
            }),
          ),
        ),
        FormFieldGroup(
          label: '题干',
          required: true,
          error: _errors['stem'],
          hint: '写清题目问什么。同一科目下题干相同会被判重，不会重复建题。',
          child: FormTextField(
            controller: _stem,
            placeholder: '如：某市 2023 年 GDP 同比增长 5.2%，则 2022 年 GDP 约为多少？',
            maxLines: 6,
            hasError: _errors.containsKey('stem'),
            onChanged: (_) {
              if (_errors.containsKey('stem')) {
                setState(() => _errors.remove('stem'));
              }
            },
          ),
        ),
        if (kTypesWithOptions.contains(_type))
          FormFieldGroup(
            label: '选项',
            required: true,
            error: _errors['options'],
            hint: '至少两条；标号（A/B/C…）由系统给出',
            child: _buildOptionsEditor(),
          ),
        FormFieldGroup(
          label: '答案',
          hint: '选择题填标号（如 B）；主观题填要点',
          child: FormTextField(
            controller: _answer,
            placeholder: '如：B',
            hasError: _errors.containsKey('answer'),
            onChanged: (_) {
              if (_errors.containsKey('answer')) {
                setState(() => _errors.remove('answer'));
              }
            },
          ),
        ),
        FormFieldGroup(
          label: '解析',
          hint: '讲清怎么算出来的，这段会在刷题时给用户看',
          child: FormTextField(
            controller: _analysis,
            placeholder: '如：先用 2023 年 GDP ÷ 1.052 反推 2022 年',
            maxLines: 4,
          ),
        ),
        FormFieldGroup(
          label: '公式（可选）',
          hint: r'LaTeX 文本，如 $\frac{a}{b}$',
          child: FormTextField(
            controller: _formula,
            placeholder: r'$\frac{a}{b}$',
          ),
        ),
        FormFieldGroup(
          label: '难度',
          error: _errors['difficulty'],
          hint: '不选就是「未标难度」',
          child: FormChipGroup(
            options: kQuestionDifficultyOptions,
            selected: _difficulty.isEmpty ? null : _difficulty,
            labelOf: (String v) => kQuestionDifficultyLabels[v] ?? v,
            onChanged: (String v) => setState(() {
              _difficulty = _difficulty == v ? '' : v;
              _errors.remove('difficulty');
            }),
          ),
        ),
        FormFieldGroup(
          label: '标签（可选）',
          hint: '用顿号或逗号分隔，如「资料分析、比重」',
          child: FormTextField(controller: _tags, placeholder: '资料分析、比重'),
        ),
        FormFieldGroup(
          label: '主观题',
          hint: '打开后按「要人工判分」处理（刷题时不自动判对错）',
          child: Row(
            children: <Widget>[
              Text(
                _isSubjective ? '是' : '否',
                style: const TextStyle(
                  fontFamily: kFontFamily,
                  fontSize: 15,
                  color: AppColors.label,
                ),
              ),
              const Spacer(),
              CupertinoSwitch(
                value: _isSubjective,
                activeTrackColor: AppColors.accent,
                onChanged: (bool v) => setState(() => _isSubjective = v),
              ),
            ],
          ),
        ),
        FormFieldGroup(
          label: '判分规格（高级）',
          hint: '配置填空 / 要点判分规则；未审核的规格不会启用自动判分',
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: <Widget>[
              GestureDetector(
                onTap: () => setState(() => _specExpanded = !_specExpanded),
                child: Row(
                  children: <Widget>[
                    Text(
                      _specExpanded ? '收起规格配置' : '展开规格配置',
                      style: const TextStyle(
                        fontFamily: kFontFamily,
                        fontSize: 14,
                        color: AppColors.accent,
                      ),
                    ),
                    const SizedBox(width: 4),
                    Icon(
                      _specExpanded
                          ? CupertinoIcons.chevron_up
                          : CupertinoIcons.chevron_down,
                      size: 16,
                      color: AppColors.accent,
                    ),
                  ],
                ),
              ),
              if (_specExpanded) ...<Widget>[
                const SizedBox(height: 12),
                Text('判分模式', style: _specLabelStyle),
                const SizedBox(height: 6),
                FormChipGroup(
                  options: const <String>['subjective', 'objective'],
                  selected: _answerMode,
                  labelOf: (String v) =>
                      v == 'objective' ? '客观（自动判分）' : '主观（自评）',
                  onChanged: (String v) => setState(() => _answerMode = v),
                ),
                if (_answerMode == 'objective') ...<Widget>[
                  const SizedBox(height: 14),
                  Text(
                    '填空位（canonical / accept / tokens）',
                    style: _specLabelStyle,
                  ),
                  const SizedBox(height: 6),
                  _buildBlanksEditor(),
                  const SizedBox(height: 12),
                  Row(
                    children: <Widget>[
                      const Text('空位整体可乱序', style: _specLabelStyle),
                      const Spacer(),
                      CupertinoSwitch(
                        value: _blanksUnordered,
                        activeTrackColor: AppColors.accent,
                        onChanged: (bool v) =>
                            setState(() => _blanksUnordered = v),
                      ),
                    ],
                  ),
                  const SizedBox(height: 14),
                  Text('rubric 要点（自动判分用）', style: _specLabelStyle),
                  const SizedBox(height: 6),
                  _buildPointsEditor(),
                  const SizedBox(height: 12),
                  Text('通过率 pass_ratio（0–1）', style: _specLabelStyle),
                  const SizedBox(height: 6),
                  FormTextField(
                    controller: _passRatioController,
                    placeholder: '0.8',
                    onChanged: (String v) {
                      final double? parsed = double.tryParse(v.trim());
                      if (parsed != null) {
                        _passRatio = parsed.clamp(0.0, 1.0).toDouble();
                      }
                    },
                  ),
                  const SizedBox(height: 4),
                  Text(
                    '当前：${_passRatio.toStringAsFixed(2)}',
                    style: _specHintStyle,
                  ),
                ],
                const SizedBox(height: 14),
                Text('审核状态', style: _specLabelStyle),
                const SizedBox(height: 6),
                FormChipGroup(
                  options: const <String>['pending', 'approved'],
                  selected: _reviewStatus,
                  labelOf: (String v) => v == 'approved' ? '已审核' : '待审核',
                  onChanged: (String v) => setState(() => _reviewStatus = v),
                ),
                const SizedBox(height: 6),
                const Text('未审核的规格不会启用自动判分，会回退自评。', style: _specHintStyle),
              ],
            ],
          ),
        ),
        FormFieldGroup(
          label: '所属科目（可选）',
          hint: _loading
              ? '正在加载科目…'
              : (_profiles.isEmpty
                    ? '还没有考试档案，请先在「我的 → 考试配置」里添加'
                    : '不选也能建题；选了才方便按科目抽题'),
          child: _loading
              ? const Padding(
                  padding: EdgeInsets.symmetric(vertical: 8),
                  child: SizedBox(
                    width: 20,
                    height: 20,
                    child: CupertinoActivityIndicator(radius: 9),
                  ),
                )
              : _buildSubjectPicker(),
        ),
        if (_nodes.isNotEmpty)
          FormFieldGroup(
            label: '关联考点（可选）',
            hint: '不选也能建题',
            child: _buildNodeChips(),
          ),
        const SizedBox(height: 8),
        FormSubmitButton(
          label: _isEditing ? '保存修改' : '创建题目',
          busy: _busy,
          onPressed: _submit,
        ),
      ],
    );
  }

  /// 选项编辑区（可增删的行）。
  Widget _buildOptionsEditor() {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: <Widget>[
        for (int i = 0; i < _options.length; i++)
          Padding(
            padding: const EdgeInsets.only(bottom: 8),
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: <Widget>[
                SizedBox(
                  width: 28,
                  child: Padding(
                    padding: const EdgeInsets.only(top: 12),
                    child: Text(
                      _options[i].key,
                      style: const TextStyle(
                        fontFamily: kFontFamily,
                        fontSize: 15,
                        fontWeight: FontWeight.w600,
                        color: AppColors.secondaryLabel,
                      ),
                    ),
                  ),
                ),
                Expanded(
                  child: FormTextField(
                    controller: _options[i].text,
                    placeholder: '选项内容',
                  ),
                ),
                CupertinoButton(
                  padding: const EdgeInsets.only(left: 8, top: 8),
                  minimumSize: Size.zero,
                  onPressed: () => _removeOption(i),
                  child: const Icon(
                    CupertinoIcons.minus_circle,
                    size: 20,
                    color: AppColors.overdue,
                  ),
                ),
              ],
            ),
          ),
        CupertinoButton(
          padding: EdgeInsets.zero,
          minimumSize: Size.zero,
          onPressed: _addOption,
          child: const Text(
            '添加选项',
            style: TextStyle(
              fontFamily: kFontFamily,
              fontSize: 14,
              color: AppColors.accent,
            ),
          ),
        ),
      ],
    );
  }

  /// 填空位编辑区（高级判分规格）。
  Widget _buildBlanksEditor() {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: <Widget>[
        for (int i = 0; i < _blanks.length; i++)
          Container(
            margin: const EdgeInsets.only(bottom: 8),
            padding: const EdgeInsets.all(10),
            decoration: BoxDecoration(
              color: AppColors.card,
              borderRadius: BorderRadius.circular(AppRadii.chip),
              border: Border.all(color: AppColors.separator, width: 0.5),
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: <Widget>[
                Row(
                  children: <Widget>[
                    Text('空位 ${i + 1}', style: _specLabelStyle),
                    const Spacer(),
                    CupertinoButton(
                      padding: EdgeInsets.zero,
                      minimumSize: Size.zero,
                      onPressed: () => _removeBlank(i),
                      child: const Icon(
                        CupertinoIcons.minus_circle,
                        size: 18,
                        color: AppColors.overdue,
                      ),
                    ),
                  ],
                ),
                FormTextField(
                  controller: _blanks[i].canonicalController,
                  placeholder: '标准答案 canonical',
                ),
                const SizedBox(height: 6),
                FormTextField(
                  controller: _blanks[i].acceptController,
                  placeholder: '可接受答案，逗号分隔',
                ),
                const SizedBox(height: 6),
                FormTextField(
                  controller: _blanks[i].tokensController,
                  placeholder: '命中关键词 tokens，逗号分隔',
                ),
                const SizedBox(height: 6),
                Row(
                  children: <Widget>[
                    const Text('空内乱序', style: _specHintStyle),
                    const Spacer(),
                    CupertinoSwitch(
                      value: _blanks[i].unorderedItems,
                      activeTrackColor: AppColors.accent,
                      onChanged: (bool v) =>
                          setState(() => _blanks[i].unorderedItems = v),
                    ),
                  ],
                ),
              ],
            ),
          ),
        CupertinoButton(
          padding: EdgeInsets.zero,
          minimumSize: Size.zero,
          onPressed: _addBlank,
          child: const Text(
            '+ 添加空位',
            style: TextStyle(
              fontFamily: kFontFamily,
              fontSize: 14,
              color: AppColors.accent,
            ),
          ),
        ),
      ],
    );
  }

  /// rubric 要点编辑区（高级判分规格）。
  Widget _buildPointsEditor() {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: <Widget>[
        for (int i = 0; i < _rubricPoints.length; i++)
          Container(
            margin: const EdgeInsets.only(bottom: 8),
            padding: const EdgeInsets.all(10),
            decoration: BoxDecoration(
              color: AppColors.card,
              borderRadius: BorderRadius.circular(AppRadii.chip),
              border: Border.all(color: AppColors.separator, width: 0.5),
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: <Widget>[
                Row(
                  children: <Widget>[
                    Text('要点 ${i + 1}', style: _specLabelStyle),
                    const Spacer(),
                    CupertinoButton(
                      padding: EdgeInsets.zero,
                      minimumSize: Size.zero,
                      onPressed: () => _removePoint(i),
                      child: const Icon(
                        CupertinoIcons.minus_circle,
                        size: 18,
                        color: AppColors.overdue,
                      ),
                    ),
                  ],
                ),
                FormTextField(
                  controller: _rubricPoints[i].keyController,
                  placeholder: '要点 key',
                ),
                const SizedBox(height: 6),
                FormTextField(
                  controller: _rubricPoints[i].tokensController,
                  placeholder: '命中关键词 tokens，逗号分隔',
                ),
                const SizedBox(height: 6),
                Row(
                  children: <Widget>[
                    const Text('必需命中', style: _specHintStyle),
                    const Spacer(),
                    CupertinoSwitch(
                      value: _rubricPoints[i].required,
                      activeTrackColor: AppColors.accent,
                      onChanged: (bool v) =>
                          setState(() => _rubricPoints[i].required = v),
                    ),
                  ],
                ),
              ],
            ),
          ),
        CupertinoButton(
          padding: EdgeInsets.zero,
          minimumSize: Size.zero,
          onPressed: _addPoint,
          child: const Text(
            '+ 添加要点',
            style: TextStyle(
              fontFamily: kFontFamily,
              fontSize: 14,
              color: AppColors.accent,
            ),
          ),
        ),
      ],
    );
  }

  /// 科目选择（按考试档案分组）。
  Widget _buildSubjectPicker() {
    if (_profiles.isEmpty) {
      return const FormEmptyHint(text: '暂无可选科目');
    }
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: <Widget>[
        for (final Map<String, Object?> profile in _profiles) ...<Widget>[
          Text(
            '${profile['target_label'] ?? profile['label'] ?? '考试档案'}',
            style: const TextStyle(
              fontFamily: kFontFamily,
              fontSize: 13,
              fontWeight: FontWeight.w600,
              color: AppColors.secondaryLabel,
            ),
          ),
          const SizedBox(height: 6),
          FutureBuilder<List<Map<String, Object?>>>(
            future: _subjectsOf('${profile['id'] ?? ''}'),
            builder:
                (
                  BuildContext context,
                  AsyncSnapshot<List<Map<String, Object?>>> snapshot,
                ) {
                  if (snapshot.connectionState == ConnectionState.waiting) {
                    return const Padding(
                      padding: EdgeInsets.all(6),
                      child: CupertinoActivityIndicator(radius: 8),
                    );
                  }
                  final List<Map<String, Object?>> subjects =
                      snapshot.data ?? const <Map<String, Object?>>[];
                  if (subjects.isEmpty) {
                    return const Padding(
                      padding: EdgeInsets.all(6),
                      child: Text(
                        '（该档案下没有科目）',
                        style: TextStyle(
                          fontFamily: kFontFamily,
                          fontSize: 12,
                          color: AppColors.tertiaryLabel,
                        ),
                      ),
                    );
                  }
                  return Wrap(
                    spacing: 8,
                    runSpacing: 8,
                    children: <Widget>[
                      for (final Map<String, Object?> s in subjects)
                        _MiniChip(
                          label: '${s['name'] ?? s['title'] ?? ''}',
                          selected: '${s['id'] ?? ''}' == _subjectId,
                          onTap: () => _pickSubject('${s['id'] ?? ''}'),
                        ),
                    ],
                  );
                },
          ),
          const SizedBox(height: 10),
        ],
      ],
    );
  }

  /// 科目缓存（同一档案只拉一次）。
  static final Map<String, List<Map<String, Object?>>> _subjectCache =
      <String, List<Map<String, Object?>>>{};

  Future<List<Map<String, Object?>>> _subjectsOf(String profileId) async {
    if (profileId.isEmpty) return const <Map<String, Object?>>[];
    final List<Map<String, Object?>>? cached = _subjectCache[profileId];
    if (cached != null) return cached;
    try {
      final List<Map<String, Object?>> list = await loadPracticeSubjects(
        profileId,
      );
      _subjectCache[profileId] = list;
      return list;
    } catch (_) {
      return const <Map<String, Object?>>[];
    }
  }

  Widget _buildNodeChips() {
    return Wrap(
      spacing: 8,
      runSpacing: 8,
      children: <Widget>[
        _MiniChip(
          label: '不指定考点',
          selected: _knowledgeNodeId.isEmpty,
          onTap: () => setState(() => _knowledgeNodeId = ''),
        ),
        for (final Map<String, Object?> n in _nodes)
          _MiniChip(
            label: '${n['title'] ?? ''}',
            selected: '${n['id'] ?? ''}' == _knowledgeNodeId,
            onTap: () => setState(() => _knowledgeNodeId = '${n['id'] ?? ''}'),
          ),
      ],
    );
  }
}

/// 一个选项草稿（标号 + 内容）。
class _OptionDraft {
  _OptionDraft({required this.key, String text = ''})
    : text = TextEditingController(text: text);

  final String key;
  final TextEditingController text;

  void dispose() => text.dispose();
}

/// 逗号 / 顿号分隔的文本 → 去空字符串列表。
List<String> _splitSpecList(String raw) {
  return raw
      .split(RegExp(r'[,，、;；]+'))
      .map((String s) => s.trim())
      .where((String s) => s.isNotEmpty)
      .toList(growable: false);
}

/// 一个填空位草稿。
class _BlankDraft {
  _BlankDraft({
    String canonical = '',
    List<String> accept = const <String>[],
    List<String> tokens = const <String>[],
    this.unorderedItems = false,
  }) : canonicalController = TextEditingController(text: canonical),
       acceptController = TextEditingController(text: accept.join(',')),
       tokensController = TextEditingController(text: tokens.join(','));

  final TextEditingController canonicalController;
  final TextEditingController acceptController;
  final TextEditingController tokensController;
  bool unorderedItems;

  String get canonical => canonicalController.text.trim();
  List<String> get accept => _splitSpecList(acceptController.text);
  List<String> get tokens => _splitSpecList(tokensController.text);

  void dispose() {
    canonicalController.dispose();
    acceptController.dispose();
    tokensController.dispose();
  }
}

/// rubric 的一个要点草稿。
class _PointDraft {
  _PointDraft({
    String key = '',
    List<String> tokens = const <String>[],
    this.required = false,
  }) : keyController = TextEditingController(text: key),
       tokensController = TextEditingController(text: tokens.join(','));

  final TextEditingController keyController;
  final TextEditingController tokensController;
  bool required;

  String get key => keyController.text.trim();
  List<String> get tokens => _splitSpecList(tokensController.text);

  void dispose() {
    keyController.dispose();
    tokensController.dispose();
  }
}

/// 小圆角 chip（科目 / 考点选择用）。
class _MiniChip extends StatelessWidget {
  const _MiniChip({
    required this.label,
    required this.selected,
    required this.onTap,
  });

  final String label;
  final bool selected;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    return GestureDetector(
      onTap: onTap,
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 7),
        decoration: BoxDecoration(
          color: selected ? AppColors.accent : AppColors.card,
          borderRadius: BorderRadius.circular(AppRadii.chip),
          border: Border.all(
            color: selected ? AppColors.accent : AppColors.separator,
            width: 0.5,
          ),
        ),
        child: Text(
          label,
          style: TextStyle(
            fontFamily: kFontFamily,
            fontSize: 13,
            color: selected ? CupertinoColors.white : AppColors.label,
          ),
        ),
      ),
    );
  }
}
