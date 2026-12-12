// 练习答题页（练习 R1 · 任务 C2）。
//
// 职责：逐题作答 → 客户端判分 → 提交一次练习。
//
// ── 三条设计决定 ──────────────────────────────────────────────────────────
// 1) **不限时**：练习不是模考，不设倒计时，也不在离开时自动交卷。
//    用户可以中途退出（退出就当没提交，不留半截记录）。
// 2) **客户端判分**：自己的题后端下发了 answer，本地就能判对错，
//    提交后立刻能看到结果；公共题没有答案，必须由用户「自评」对/错。
// 3) **判分口径与服务端一致**：`is_correct` 只有三种值 ——
//    true（对）/ false（错）/ null（未判定）。
//    跳过未作答的题、以及还没自评的公共题，都记 null，
//    服务端把它们计入 total 但不计 correct/wrong（unjudged）。
//
// ── 本地轮次（任务 D1）────────────────────────────────────────────────────
// 题目已改为从本机 SQLite 抽，所以「要不要上传云端会话」变成一个需要判断的事：
//   · 整轮每道题都有云端 uuid（`serverId`）→ 照旧 `POST /practice-sessions`，
//     云端是账本，历史页能回看；
//   · 只要有一道「只在本机」的题 → **整轮不上传**。云端
//     `practice_answers.question_id` 是外键，缺一道就整次会话都提交不了；
//     而部分上传会落一条题数对不上的半截记录，比不建更糟。此时用
//     `submitPracticeLocally` 在本地汇总，直接把结果交给结果页。
import 'package:flutter/cupertino.dart';

import '../api/api_client.dart';
import '../api/practice_api.dart';
import '../local/local.dart'
    show LocalPracticeSubmit, submitPracticeLocally;
import '../theme/app_theme.dart';
import '../widgets/form_field.dart';
import 'practice_result_page.dart';

class PracticeAnsweringPage extends StatefulWidget {
  const PracticeAnsweringPage({
    super.key,
    required this.questions,
    required this.source,
    this.subjectId,
    this.knowledgeNodeId,
    this.examProfileId,
    this.subjectName,
    this.localOnlyQuestionIds = const <String>{},
  });

  final List<PracticeQuestion> questions;
  final PracticeSource source;
  final String? subjectId;
  final String? knowledgeNodeId;
  final String? examProfileId;
  final String? subjectName;

  /// 「只在本机、云端没有」的题 id（来自 `pickPracticeQuestions` 的
  /// `isLocalOnly`）。
  ///
  /// 为什么由配置页传进来而不是在这里自己查：这个信息在抽题那一刻是确定的，
  /// 重建一遍要再查库、而且抽题是随机的，重查未必对得上同一批题。
  /// 空集合 = 整轮都是云端题（也是「从云端抽题」那条老路径的默认值）。
  final Set<String> localOnlyQuestionIds;

  @override
  State<PracticeAnsweringPage> createState() => _PracticeAnsweringPageState();
}

/// 一道题在本地的作答状态。
class _AnswerState {
  _AnswerState(this.question);

  final PracticeQuestion question;

  /// 用户选中的选项 key 集合（多选会 >1）。
  final Set<String> selected = <String>{};
  /// 自评结果：null = 还没评 / 不需要评。
  bool? selfJudged;

  /// 文本作答（填空 / 计算 / 简答等无选项题）。
  /// ★ m42080：以前只有 selected + selfJudged，填空题无处可写，永远判不了。
  final TextEditingController textController = TextEditingController();

  /// 看过这道题花了多久（毫秒），提交时一并上报。
  int elapsedMs = 0;

  /// 用户写的文本答案（已 trim）。
  String get textAnswer => textController.text.trim();

  bool get answered =>
      selected.isNotEmpty || selfJudged != null || textAnswer.isNotEmpty;

  /// 客户端判分：自己的题用 answer 比对；公共题用自评。
  bool? get isCorrect {
    if (question.hasAnswer && question.answer != null) {
      if (question.wantsFreeText) {
        // ★ m42080：文本题（含填空）拿用户输出与标准答案归一后比。
        //   口径与 server/mock_report.mjs 的 normalizeAnswerText 一致：
        //   去空白 + 去标点 + NFKC 折半角 + 大写，然后逐字比。
        //   不做“按空拆开逐空比”——标准答案里的“、”已被归一掉，拆不出来。
        final String expected = _normalizeFreeText(question.answer!);
        final String actual = _normalizeFreeText(textAnswer);
        if (actual.isEmpty || expected.isEmpty) return null;
        return expected == actual;
      }
      final String expected = _normalizeAnswer(question.answer!);
      final String actual = _normalizeAnswer(selected.join(''));
      if (actual.isEmpty) return null; // 没作答 → 未判定
      return expected == actual;
    }
    // 没有标准答案：只认自评。
    return selfJudged;
  }

  /// 文本题归一：与 server/mock_report.mjs 的 normalizeAnswerText 同口径 ——
  /// NFKC 折半角 → 去空白与标点 → 大写。保留中文与数字。
  ///
  /// ★ 老实现 `_normalizeAnswer` 用 `[^A-Za-z]` 切分，中文全被吃掉，
  ///   填空答案“张江模力社区”归一成空串，于是永远判「未判定」。
  static String _normalizeFreeText(String raw) {
    // Dart 没有内置 NFKC；填空场景下的全角字母/数字由下面两步覆盖：
    //   ① 全角 ASCII（FF01-FF5E）映射回半角；全角空格（3000）当普通空白。
    final String folded = raw.replaceAllMapped(
      RegExp(r'[\uFF01-\uFF5E]'),
      (Match m) => String.fromCharCode(m.group(0)!.codeUnitAt(0) - 0xFEE0),
    );
    return folded
        .replaceAll(RegExp(r'[\s\u3000]'), '')
        .replaceAll(RegExp(r'''[，。！？；：（）【】《》、,.!?;:\(\)\[\]<>"'`]'''), '')
        .toUpperCase();
  }
  /// 把答案归一成可比的形式：去空白、转大写、多选按字母排序。
  static String _normalizeAnswer(String raw) {
    final List<String> parts = raw
        .toUpperCase()
        .split(RegExp(r'[^A-Za-z]'))
        .where((String s) => s.isNotEmpty)
        .toList();
    parts.sort();
    return parts.join('');
  }

  /// 用户答案的展示文本（多选时按选项 key 顺序拼）。
  String get userAnswerText {
    if (question.wantsFreeText) return textAnswer;
    if (selected.isEmpty) return '';
    final List<String> keys = selected.toList()..sort();
    return keys.join('');
  }

  /// 释放资源。
  void dispose() => textController.dispose();
}

class _PracticeAnsweringPageState extends State<PracticeAnsweringPage> {
  final PracticeApi _api = PracticeApi();
  late final List<_AnswerState> _states;

  /// 本轮是否「整轮可上传」。
  ///
  /// 判据只看抽题时给的名单，不猜 id 形状：本地题的 id 是 `serverId ?? localId`，
  /// 云端题的 id 恰好是 uuid —— 靠字符串猜「像不像 uuid」在地题库换 id 规则后会静默失效。
  bool get _canUploadToCloud => widget.localOnlyQuestionIds.isEmpty;
  int _index = 0;
  bool _submitting = false;
  String? _bannerError;

  @override
  void initState() {
    super.initState();
    _states = widget.questions.map((PracticeQuestion q) => _AnswerState(q)).toList();
  }

  @override
  void dispose() {
    // ★ m42080：每题的文本控制器要跟着页面一起释放。
    for (final _AnswerState s in _states) {
      s.dispose();
    }
    _api.close();
    super.dispose();
  }

  _AnswerState get _current => _states[_index];

  void _toggleOption(String key) {
    setState(() {
      final _AnswerState s = _current;
      if (s.question.isMulti) {
        if (s.selected.contains(key)) {
          s.selected.remove(key);
        } else {
          s.selected.add(key);
        }
      } else {
        // 单选：再点一次取消（让用户能改主意）。
        if (s.selected.contains(key)) {
          s.selected.clear();
        } else {
          s.selected
            ..clear()
            ..add(key);
        }
      }
      // 改了答案就作废之前的自评。
      s.selfJudged = null;
    });
  }

  void _selfJudge(bool correct) {
    setState(() => _current.selfJudged = correct);
  }

  void _go(int delta) {
    setState(() {
      _index = (_index + delta).clamp(0, _states.length - 1);
    });
  }

  /// 提交：把每题的作答汇总调 `POST /practice-sessions`。
  Future<void> _submit() async {
    if (_submitting) return;

    // 有没自评的公共题 → 先提醒一次（不强制，跳过就记未判定）。
    final List<int> pendingSelf = <int>[];
    for (int i = 0; i < _states.length; i += 1) {
      final _AnswerState s = _states[i];
      // ★ m42080：文本作答题的作答在 textAnswer 里，不在 selected 里。
      if (!s.question.hasAnswer &&
          (s.selected.isNotEmpty || s.textAnswer.isNotEmpty) &&
          s.selfJudged == null) {
        pendingSelf.add(i);
      }
    }
    if (pendingSelf.isNotEmpty) {
      final bool? ok = await _confirmPendingSelf(pendingSelf.length);
      if (!mounted) return;
      if (ok != true) {
        setState(() => _index = pendingSelf.first);
        return;
      }
    }

    setState(() {
      _submitting = true;
      _bannerError = null;
    });

    final List<PracticeAnswerInput> answers = _states.map((_AnswerState s) {
      return PracticeAnswerInput(
        questionId: s.question.id,
        userAnswer: s.userAnswerText.isEmpty ? null : s.userAnswerText,
        isCorrect: s.isCorrect,
        durationMs: s.elapsedMs,
      );
    }).toList(growable: false);

    final List<PracticeLocalAnswer> localStates = _states
        .map(
          (_AnswerState s) => PracticeLocalAnswer(
            questionId: s.question.id,
            userAnswer: s.userAnswerText,
            correctAnswer: s.question.answer,
            isCorrect: s.isCorrect,
            hasAnswer: s.question.hasAnswer,
          ),
        )
        .toList(growable: false);

    try {
      if (!_canUploadToCloud) {
        await _submitLocallyOnly(localStates);
        return;
      }
      final PracticeSubmitResult result = await _api.submitSession(
        answers: answers,
        subjectId: widget.subjectId,
        knowledgeNodeId: widget.knowledgeNodeId,
        source: widget.source,
      );
      if (!mounted) return;
      await Navigator.of(context).pushReplacement<void, void>(
        appRoute<void>(
          context,
          PracticeResultPage(
            sessionId: result.sessionId,
            questions: widget.questions,
            states: localStates,
            submitResult: result,
            source: widget.source,
            subjectId: widget.subjectId,
            knowledgeNodeId: widget.knowledgeNodeId,
            examProfileId: widget.examProfileId,
            subjectName: widget.subjectName,
            localOnlyQuestionIds: widget.localOnlyQuestionIds,
          ),
        ),
      );
    } on ApiException catch (e) {
      if (!mounted) return;
      setState(() {
        _submitting = false;
        _bannerError = e.isNetworkError
            ? '${e.message}\n练习记录没有保存成功，请确认后端在运行后重试。'
            : e.message;
      });
    }
  }

  /// 本地轮次：不上传云端，只在本地汇总后直接进结果页。
  ///
  /// 为什么不在这里「尽力上传能上传的那部分」：一次会话要么整体存在、
  /// 要么整体不存在。半个会话会让历史页显示一条题数对不上的记录，
  /// 用户回头复盘时看到的是错的账 —— 比不上传更糟。
  ///
  /// 为什么不在跳转前弹「本轮练习已保存在本地」：那要在写操作中间插一个
  /// 需要用户点「知道了」的弹窗，纯粹挡路。这句话交给结果页顶部的说明条
  /// 说 —— 用户到那儿本来就要看成绩，顺带就看到归属了。
  Future<void> _submitLocallyOnly(List<PracticeLocalAnswer> localStates) async {
    final LocalPracticeSubmit local;
    try {
      local = await submitPracticeLocally(answers: localStates);
    } catch (e) {
      // 本地汇总本身不联网、也不抛 ApiException，但它是 Future（以后改成落库
      // 就会真的失败）。单独兜住，别让用户卡在「提交中」的转圈上。
      if (!mounted) return;
      setState(() {
        _submitting = false;
        _bannerError = '练习结果没能生成：$e';
      });
      return;
    }
    if (!mounted) return;
    await Navigator.of(context).pushReplacement<void, void>(
      appRoute<void>(
        context,
        PracticeResultPage(
          // 本地轮次没有云端会话 id：交给 `LocalPracticeSubmit` 生成
          // `local-<uuid>`，历史页据此能看出「这条不是云端记录」。
          sessionId: local.toSubmitResult().sessionId,
          questions: widget.questions,
          states: localStates,
          // 只给 localSubmit、不给 submitResult：结果页据此知道「这条成绩
          // 是本地算的」，提示文案与可用的写操作都不一样。
          localSubmit: local,
          source: widget.source,
          subjectId: widget.subjectId,
          knowledgeNodeId: widget.knowledgeNodeId,
          examProfileId: widget.examProfileId,
          subjectName: widget.subjectName,
          localOnlyQuestionIds: widget.localOnlyQuestionIds,
        ),
      ),
    );
  }

  Future<bool?> _confirmPendingSelf(int count) {
    return showCupertinoDialog<bool>(
      context: context,
      builder: (BuildContext ctx) => CupertinoAlertDialog(
        title: const Text(
          '还有题没自评',
          style: TextStyle(fontFamily: kFontFamily, fontSize: 17),
        ),
        content: Text(
          '$count 道公共题还没有标对错。没标的会算作「未判定」，不计入正确率。\n'
          '现在要提交吗？',
          style: const TextStyle(fontFamily: kFontFamily, fontSize: 14),
        ),
        actions: <Widget>[
          CupertinoDialogAction(
            onPressed: () => Navigator.of(ctx).pop(false),
            child: const Text('去自评', style: TextStyle(fontFamily: kFontFamily)),
          ),
          CupertinoDialogAction(
            isDefaultAction: true,
            onPressed: () => Navigator.of(ctx).pop(true),
            child: const Text('仍然提交', style: TextStyle(fontFamily: kFontFamily)),
          ),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final _AnswerState s = _current;
    final PracticeQuestion q = s.question;
    final bool isLast = _index == _states.length - 1;

    return CupertinoPageScaffold(
      backgroundColor: AppColors.groupedBackground,
      child: SafeArea(
        bottom: false,
        child: Column(
          children: <Widget>[
            _buildHeader(s),
            Expanded(
              child: ListView(
                physics: const BouncingScrollPhysics(
                  parent: AlwaysScrollableScrollPhysics(),
                ),
                padding: const EdgeInsets.fromLTRB(
                  AppSpacing.page,
                  12,
                  AppSpacing.page,
                  24,
                ),
                children: <Widget>[
                  if (_bannerError != null)
                    FormErrorBanner(message: _bannerError!),
                  if (!_canUploadToCloud) _buildLocalOnlyHint(),
                  _buildStem(q),
                  const SizedBox(height: 16),
                  ..._buildOptions(s),
                  if (!q.hasAnswer) ...<Widget>[
                    const SizedBox(height: 16),
                    _buildSelfJudge(s),
                  ],
                ],
              ),
            ),
            _buildBottomBar(isLast),
          ],
        ),
      ),
    );
  }

  Widget _buildHeader(_AnswerState s) {
    return Container(
      padding: const EdgeInsets.fromLTRB(AppSpacing.page, 8, AppSpacing.page, 10),
      decoration: const BoxDecoration(
        color: AppColors.card,
        border: Border(bottom: BorderSide(color: AppColors.separator, width: 0.5)),
      ),
      child: Row(
        children: <Widget>[
          Text(
            '第 ${_index + 1}/${_states.length} 题',
            style: const TextStyle(
              fontFamily: kFontFamily,
              fontSize: 15,
              fontWeight: FontWeight.w600,
              color: AppColors.label,
            ),
          ),
          const SizedBox(width: 8),
          Expanded(
            child: Text(
              s.question.typeLabel,
              style: const TextStyle(
                fontFamily: kFontFamily,
                fontSize: 13,
                color: AppColors.secondaryLabel,
              ),
            ),
          ),
          Text(
            s.answered ? '已作答' : '未作答',
            style: TextStyle(
              fontFamily: kFontFamily,
              fontSize: 12,
              color: s.answered ? AppColors.accent : AppColors.tertiaryLabel,
            ),
          ),
        ],
      ),
    );
  }

  /// 本地轮次在作答页顶部先说一句，免得用户提交后才发现「没存到云端」。
  Widget _buildLocalOnlyHint() {
    return Padding(
      padding: const EdgeInsets.only(bottom: 10),
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
        decoration: BoxDecoration(
          color: AppColors.accent.withValues(alpha: 0.08),
          borderRadius: BorderRadius.circular(AppRadii.card),
        ),
        child: const Text(
          '本轮有只在本机的题，提交后成绩只在本地计算，不会上传云端。',
          style: TextStyle(
            fontFamily: kFontFamily,
            fontSize: 12,
            height: 1.4,
            color: AppColors.secondaryLabel,
          ),
        ),
      ),
    );
  }

  Widget _buildStem(PracticeQuestion q) {
    return Container(
      padding: const EdgeInsets.all(16),
      decoration: BoxDecoration(
        color: AppColors.card,
        borderRadius: BorderRadius.circular(AppRadii.card),
      ),
      child: Text(
        q.stem,
        style: const TextStyle(
          fontFamily: kFontFamily,
          fontSize: 16,
          height: 1.55,
          color: AppColors.label,
        ),
      ),
    );
  }

  List<Widget> _buildOptions(_AnswerState s) {
    // ★ m42080：文本作答题（填空题等）优先——它们通常没有选项，
    //   以前这里只看 options.isEmpty 就弹「这是一道主观题」，填空题永远没输入框。
    if (s.question.wantsFreeText) {
      return <Widget>[_buildFreeTextInput(s)];
    }
    if (s.question.options.isEmpty) {
      return <Widget>[
        Container(
          padding: const EdgeInsets.all(14),
          decoration: BoxDecoration(
            color: AppColors.card,
            borderRadius: BorderRadius.circular(AppRadii.card),
          ),
          child: const Text(
            '这道题没有选项，也没有标准答案。先自行作答，再判断对错。',
            style: TextStyle(
              fontFamily: kFontFamily,
              fontSize: 14,
              height: 1.5,
              color: AppColors.secondaryLabel,
            ),
          ),
        ),
      ];
    }
    return s.question.options.map((PracticeOption o) {
      final bool active = s.selected.contains(o.key);
      return Padding(
        padding: const EdgeInsets.only(bottom: 10),
        child: GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTap: () => _toggleOption(o.key),
          child: AnimatedContainer(
            duration: AppDurations.countdown,
            curve: Curves.easeInOut,
            padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
            decoration: BoxDecoration(
              color: active ? AppColors.accent.withValues(alpha: 0.08) : AppColors.card,
              borderRadius: BorderRadius.circular(AppRadii.card),
              border: Border.all(
                color: active ? AppColors.accent : AppColors.separator,
                width: active ? 1 : 0.5,
              ),
            ),
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: <Widget>[
                Container(
                  width: 22,
                  height: 22,
                  alignment: Alignment.center,
                  decoration: BoxDecoration(
                    shape: s.question.isMulti ? BoxShape.rectangle : BoxShape.circle,
                    color: active ? AppColors.accent : CupertinoColors.transparent,
                    borderRadius:
                        s.question.isMulti ? BorderRadius.circular(6) : null,
                    border: Border.all(
                      color: active ? AppColors.accent : AppColors.tertiaryLabel,
                      width: 1,
                    ),
                  ),
                  child: active
                      ? const Icon(
                          CupertinoIcons.check_mark,
                          size: 13,
                          color: CupertinoColors.white,
                        )
                      : null,
                ),
                const SizedBox(width: 10),
                Expanded(
                  child: Text(
                    o.text,
                    style: TextStyle(
                      fontFamily: kFontFamily,
                      fontSize: 15,
                      height: 1.45,
                      color: AppColors.label,
                    ),
                  ),
                ),
              ],
            ),
          ),
        ),
      );
    }).toList(growable: false);
  }

  /// 文本作答输入框（填空 / 计算 / 简答）。
  ///
  /// ★ m42080：这是本次修复的核心 —— 填空题原本没有输入框，无法作答。
  Widget _buildFreeTextInput(_AnswerState s) {
    return Container(
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(
        color: AppColors.card,
        borderRadius: BorderRadius.circular(AppRadii.card),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          const Text(
            '请填写答案',
            style: TextStyle(
              fontFamily: kFontFamily,
              fontSize: 13,
              fontWeight: FontWeight.w600,
              color: AppColors.label,
            ),
          ),
          const SizedBox(height: 8),
          CupertinoTextField(
            controller: s.textController,
            placeholder: '在此输入你的答案',
            maxLines: 4,
            minLines: 1,
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
            style: const TextStyle(
              fontFamily: kFontFamily,
              fontSize: 15,
              height: 1.45,
              color: AppColors.label,
            ),
            placeholderStyle: const TextStyle(
              fontFamily: kFontFamily,
              fontSize: 15,
              color: AppColors.tertiaryLabel,
            ),
            decoration: BoxDecoration(
              color: AppColors.groupedBackground,
              borderRadius: BorderRadius.circular(AppRadii.chip),
              border: Border.all(color: AppColors.separator, width: 0.5),
            ),
            onChanged: (_) => setState(() {}),
          ),
          const SizedBox(height: 6),
          const Text(
            '按完整答案填写。全角/半角、空格与标点不影响判分。',
            style: TextStyle(
              fontFamily: kFontFamily,
              fontSize: 12,
              height: 1.4,
              color: AppColors.tertiaryLabel,
            ),
          ),
        ],
      ),
    );
  }
  Widget _buildSelfJudge(_AnswerState s) {
    return Container(
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(
        color: AppColors.dueSoon.withValues(alpha: 0.08),
        borderRadius: BorderRadius.circular(AppRadii.card),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          const Text(
            '该题不提供答案，请自评',
            style: TextStyle(
              fontFamily: kFontFamily,
              fontSize: 14,
              fontWeight: FontWeight.w600,
              color: AppColors.label,
            ),
          ),
          const SizedBox(height: 4),
          const Text(
            '公共题由他人上传，标准答案不对外公开，所以只能由你自己判断对错。',
            style: TextStyle(
              fontFamily: kFontFamily,
              fontSize: 12,
              height: 1.4,
              color: AppColors.secondaryLabel,
            ),
          ),
          const SizedBox(height: 12),
          Row(
            children: <Widget>[
              Expanded(
                child: CupertinoButton(
                  color: AppColors.normal,
                  borderRadius: BorderRadius.circular(AppRadii.chip + 4),
                  padding: const EdgeInsets.symmetric(vertical: 12),
                  onPressed: () => _selfJudge(true),
                  child: const Text(
                    '我答对了',
                    style: TextStyle(
                      fontFamily: kFontFamily,
                      fontSize: 15,
                      fontWeight: FontWeight.w600,
                      color: CupertinoColors.white,
                    ),
                  ),
                ),
              ),
              const SizedBox(width: 10),
              Expanded(
                child: CupertinoButton(
                  color: AppColors.overdue,
                  borderRadius: BorderRadius.circular(AppRadii.chip + 4),
                  padding: const EdgeInsets.symmetric(vertical: 12),
                  onPressed: () => _selfJudge(false),
                  child: const Text(
                    '我答错了',
                    style: TextStyle(
                      fontFamily: kFontFamily,
                      fontSize: 15,
                      fontWeight: FontWeight.w600,
                      color: CupertinoColors.white,
                    ),
                  ),
                ),
              ),
            ],
          ),
          if (s.selfJudged != null) ...<Widget>[
            const SizedBox(height: 8),
            Text(
              s.selfJudged == true ? '已标记：答对' : '已标记：答错',
              style: const TextStyle(
                fontFamily: kFontFamily,
                fontSize: 12,
                color: AppColors.secondaryLabel,
              ),
            ),
          ],
        ],
      ),
    );
  }

  Widget _buildBottomBar(bool isLast) {
    return Container(
      padding: const EdgeInsets.fromLTRB(AppSpacing.page, 10, AppSpacing.page, 14),
      decoration: const BoxDecoration(
        color: AppColors.card,
        border: Border(top: BorderSide(color: AppColors.separator, width: 0.5)),
      ),
      child: Row(
        children: <Widget>[
          CupertinoButton(
            padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
            onPressed: _index == 0 ? null : () => _go(-1),
            child: const Text(
              '上一题',
              style: TextStyle(fontFamily: kFontFamily, fontSize: 15),
            ),
          ),
          const SizedBox(width: 10),
          Expanded(
            child: CupertinoButton(
              color: AppColors.accent,
              borderRadius: BorderRadius.circular(AppRadii.chip + 4),
              padding: const EdgeInsets.symmetric(vertical: 12),
              onPressed: _submitting ? null : _submit,
              child: _submitting
                  ? const SizedBox(
                      width: 20,
                      height: 20,
                      child: CupertinoActivityIndicator(
                        radius: 9,
                        color: CupertinoColors.white,
                      ),
                    )
                  : Text(
                      isLast ? '提交练习' : '提交并看结果',
                      style: const TextStyle(
                        fontFamily: kFontFamily,
                        fontSize: 16,
                        fontWeight: FontWeight.w600,
                        color: CupertinoColors.white,
                      ),
                    ),
            ),
          ),
          const SizedBox(width: 10),
          CupertinoButton(
            padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
            onPressed: isLast ? null : () => _go(1),
            child: const Text(
              '下一题',
              style: TextStyle(fontFamily: kFontFamily, fontSize: 15),
            ),
          ),
        ],
      ),
    );
  }
}
