// 限时答题页（FE-05 任务 C）。
//
// 职责：渲染组卷返回的题目、本地保存作答、倒计时与到点自动交卷、交卷后进报告页。
//
// ── 作答暂存，以及本轮仍然不做「续答」────────────────────────────────────
// 每改一题的作答都顺带落一次本机 SQLite（`saveLocalMockAnswer`）：交卷这条
// 路径因此不依赖内存状态，进程被杀掉后卷子里留的仍然是用户最后写的内容。
// 但列表页**不提供续答入口**：`listLocalMockExamsAsApi` 只给卷元数据
// （题量/模式/时间），读不到题干与选项，点进去只能是一个空答题页。所以
// 宁可坦白「不能续答」，也不给一个点了没反应的半成品恢复入口。
//
// ── 计时口径 ──────────────────────────────────────────────────────────────
// 用**绝对截止时间**（`_deadline`）而不是每秒减一：
//   * `Timer.periodic` 在 iOS/Android 上会被调度延迟，减法会越跑越慢；
//   * 截止时间由 `DateTime.now()` 反算剩余，误差不累积，锁屏回来也能立刻对齐。
//
// ── 与任务书的命名差异 ────────────────────────────────────────────────────
// 任务书写 `mock_answering_page.dart`；这里叫 `mock_exam_page.dart`，
// 因为它是「一次模考」的完整容器（答题 + 交卷 + 跳报告），
// 且仓库既有页面命名都是 `xxx_page.dart`（defect_detail_page / verify_page）。
//
// ── 交卷的两种触发 ────────────────────────────────────────────────────────
//   1. 手动：点右上角「交卷」→ 确认弹窗（提示未答题数）→ 提交；
//   2. 自动：倒计时到 0 → 立即提交（不再弹确认），提交成功后提示「时间到，已自动交卷」。
// 本地没有服务端那层「`duration_limit_ms + 60s` 宽限后才判超时」的判定：
// `auto=true` 只可能来自倒计时归零，超时与否就用这个入参；`submitted_at`
// 由 `submitLocalMockExam` 在同一个事务里自己写。
import 'dart:async';

import 'package:flutter/cupertino.dart';

import '../api/mock_api.dart';
import '../api/question_api.dart' show questionTypeLabel;
import '../local/local.dart';
import '../theme/app_theme.dart';
import 'mock_report_page.dart';

class MockExamPage extends StatefulWidget {
  const MockExamPage({
    super.key,
    required this.exam,
    required this.questions,
  });

  /// 卷子元数据（含 version —— 交卷的乐观锁基准）。
  final MockExam exam;

  /// 组卷响应顶层 `questions`（含题干与选项；`exam.entries` 只有索引）。
  final List<MockQuestion> questions;

  @override
  State<MockExamPage> createState() => _MockExamPageState();
}

class _MockExamPageState extends State<MockExamPage> {
  final Map<String, String> _answers = <String, String>{};
  /// 每题的累计停留时长（毫秒），交卷时随 `answers` 一起交给本地判分，
  /// 汇总成报告里的 `avg_duration_ms`。
  final Map<String, int> _spentMs = <String, int>{};

  int _index = 0;
  Timer? _ticker;
  DateTime? _deadline;
  DateTime _lastTick = DateTime.now();
  int _remainingMs = 0;

  bool _submitting = false;
  bool _allowPop = false;
  String? _bannerError;

  MockQuestion get _current => widget.questions[_index];

  int get _answeredCount => widget.questions
      .where((MockQuestion q) {
        final String? a = _answers[q.questionId];
        return a != null && a.trim().isNotEmpty;
      })
      .length;

  int get _unansweredCount => widget.questions.length - _answeredCount;

  bool get _isUrgent => _remainingMs <= 60 * 1000;

  /// 闪烁用：剩余时间按秒取奇偶，每两秒一个明暗循环。
  bool get _blinkOn => (_remainingMs ~/ 1000).isEven;

  @override
  void initState() {
    super.initState();
    final int? limit = widget.exam.durationLimitMs;
    if (limit != null && limit > 0) {
      _deadline = DateTime.now().add(Duration(milliseconds: limit));
      _remainingMs = limit;
    }
    _ticker = Timer.periodic(const Duration(seconds: 1), (_) => _onTick());
  }

  @override
  void dispose() {
    _ticker?.cancel();
    super.dispose();
  }

  void _onTick() {
    if (!mounted || _submitting) return;
    final DateTime now = DateTime.now();
    final int deltaMs = now.difference(_lastTick).inMilliseconds;
    _lastTick = now;

    // 计时只累计「当前正在看的那道题」，切题后自然分到新题上。
    final String qid = _current.questionId;
    _spentMs[qid] = (_spentMs[qid] ?? 0) + deltaMs;

    final DateTime? deadline = _deadline;
    if (deadline != null) {
      final int left = deadline.difference(now).inMilliseconds;
      setState(() => _remainingMs = left < 0 ? 0 : left);
      if (left <= 0) {
        // 到点：不再等用户确认（任务书 C4）
        _autoSubmit();
      }
    }
  }

  /// 把毫秒格式化成 `MM:SS`（超过 1 小时显示 `H:MM:SS`）。
  String _formatRemaining(int ms) {
    final int totalSeconds = (ms / 1000).ceil();
    final int h = totalSeconds ~/ 3600;
    final int m = (totalSeconds % 3600) ~/ 60;
    final int s = totalSeconds % 60;
    final String mm = m.toString().padLeft(2, '0');
    final String ss = s.toString().padLeft(2, '0');
    return h > 0 ? '$h:$mm:$ss' : '$mm:$ss';
  }

  /// 交卷用的作答表：键是 `MockQuestion.questionId`（本地题上等于
  /// `questionLocalId ?? localId`，见 `LocalMockQuestion.toMockQuestion`），
  /// 与 `submitLocalMockExam` 期望的键口径一致。
  ///
  /// 空作答**不放进表里**：`submitLocalMockExam` 把「不在表里」与「空串」
  /// 同样当成「有标准答案但没作答 = 错」，所以不必塞空串占位。
  Map<String, String> _buildAnswers() {
    final Map<String, String> out = <String, String>{};
    for (final MockQuestion q in widget.questions) {
      final String text = (_answers[q.questionId] ?? '').trim();
      if (text.isEmpty) continue;
      out[q.questionId] = text;
    }
    return out;
  }

  /// 本地库不可用时的统一提示（与组卷页 `mock_create_page` 同一条口径）。
  ///
  /// 交卷必须在本机写：`mock_exam_local` / `mock_exam_questions` /
  /// `mock_reports` 三张表都在本地库里，库打不开就没有第二条路，也就不做
  /// 「退回云端交卷」——云端交的是另一个 id 的卷，两边永远不同步。
  String get _localUnavailableMessage {
    final String? reason = kLocalDbUnavailableReason;
    return '本地题库不可用，暂时无法交卷。请重启 App 再试；'
        '如果一直失败，请把下面的原因告诉开发者：\n'
        '${reason ?? '本地数据库初始化失败'}\n'
        '（模考卷与作答都存在本机 SQLite 里。本次作答还在内存中，重启前请勿退出本页。）';
  }

  /// 交卷是否其实已经成功 —— 自动交卷与手动交卷可能同时到达。
  ///
  /// 不靠异常文案判断：`submitLocalMockExam` 对已交卷抛的是
  /// `LocalMockExamException('该卷已交卷')`，拿字符串比对，文案一改就静默失效。
  /// 直接回查卷子状态更稳：查到 submitted 就说明另一路已经写完报告了。
  Future<bool> _alreadySubmitted() async {
    try {
      final LocalMockExam? exam = await getLocalMockExam(widget.exam.id);
      return exam?.isSubmitted ?? false;
    } catch (e) {
      debugPrint('[mock_exam] 回查本地模考卷失败：$e');
      return false;
    }
  }

  /// 把一题的作答落到本机（fire-and-forget）。
  ///
  /// 为什么不 await：输入框 `onChanged` 每敲一个字就调一次，await 会让键盘
  /// 输入排队等磁盘，主观题直接卡成幻灯片。这里只要求「最后一次写入最终落地」。
  /// 失败也只记日志：内存里的 `_answers` 仍能保证本次交卷算对，不该为一个
  /// 暂存失败弹窗打断作答。
  void _stash(String questionId, String answerText) {
    unawaited(
      saveLocalMockAnswer(
        widget.exam.id,
        questionId: questionId,
        answerText: answerText,
        durationMs: _spentMs[questionId],
      ).catchError((Object e) {
        debugPrint('[mock_exam] 暂存作答失败：$e');
      }),
    );
  }

  Future<void> _autoSubmit() async {
    if (_submitting) return;
    await _submit(auto: true);
  }

  /// 交卷。`auto=true` 表示倒计时归零触发。
  Future<void> _submit({required bool auto}) async {
    if (_submitting) return;
    _ticker?.cancel();
    setState(() {
      _submitting = true;
      _bannerError = null;
    });

    try {
      // 本地交卷是一个事务：判分、回填每题、写 `mock_reports` 全在里面。
      // 返回的卷子已经是 submitted，报告要再读一次 —— 顺便校验报告真的落库了
      // （只拿返回值就跳报告页，等于把「报告写失败」藏起来）。
      final LocalMockExam submitted = await submitLocalMockExam(
        widget.exam.id,
        answers: _buildAnswers(),
        durationsMs: Map<String, int>.of(_spentMs),
      );
      final MockReport report = await loadLocalMockReport(submitted.localId);
      if (!mounted) return;
      await _goToReport(report, auto: auto);
    } on LocalMockExamException catch (e) {
      if (!mounted) return;
      // 「该卷已交卷」是自动交卷与手动交卷撞车时的正常竞态（云端时代对应
      // 409 `already_submitted`），不算失败：直接去读已生成的报告，而不是
      // 把用户留在答题页对着一条红色 banner。
      if (await _alreadySubmitted()) {
        await _openExistingReport();
        return;
      }
      setState(() {
        _submitting = false;
        _bannerError = e.message;
      });
    } on LocalDbUnavailableException {
      if (!mounted) return;
      setState(() {
        _submitting = false;
        _bannerError = _localUnavailableMessage;
      });
    } catch (e) {
      if (!mounted) return;
      // 这里不像云端时代那样重启 ticker：本地失败不是网络抖动，重启只会在
      // 倒计时归零后反复自动交卷、反复失败，把错误横幅刷成噪音。
      setState(() {
        _submitting = false;
        _bannerError = kLocalDbReady ? '交卷失败：$e' : _localUnavailableMessage;
      });
    }
  }

  Future<void> _openExistingReport() async {
    try {
      final MockReport report = await loadLocalMockReport(widget.exam.id);
      if (!mounted) return;
      _ticker?.cancel();
      Navigator.of(context).pushReplacement<void, void>(
        appRoute<void>(
          context,
          MockReportPage(
            examId: widget.exam.id,
            report: report,
            questions: widget.questions,
            // 这条路径是「另一路已经交卷」，本次并没有走到时间归零，不冒充超时。
            timedOut: false,
            elapsedMs: report.overallDurationMs ?? 0,
          ),
        ),
      );
    } on LocalMockExamException catch (e) {
      if (!mounted) return;
      setState(() {
        _submitting = false;
        _bannerError = '该卷已提交，但读取报告失败：${e.message}';
      });
    } on LocalDbUnavailableException {
      if (!mounted) return;
      setState(() {
        _submitting = false;
        _bannerError = _localUnavailableMessage;
      });
    }
  }

  Future<void> _goToReport(MockReport report, {required bool auto}) async {
    if (auto) {
      await _showTimedOutDialog();
      if (!mounted) return;
    }
    Navigator.of(context).pushReplacement<void, void>(
      appRoute<void>(
        context,
        MockReportPage(
          examId: widget.exam.id,
          report: report,
          questions: widget.questions,
          // `auto` 只可能来自倒计时归零（手动交卷走 `_confirmSubmit`），
          // 所以它本身就是「本次是否超时」的判据 —— 本地没有服务端那层宽限。
          timedOut: auto,
          // 报告里的 `avg_duration_ms.overall` 是每题的**平均**停留，与用时
          // 不是一回事；传 0 让报告页回落到它自己算的口径（见报告页 usedMs）。
          elapsedMs: report.overallDurationMs ?? 0,
        ),
      ),
    );
  }

  Future<void> _showTimedOutDialog() async {
    await showCupertinoDialog<void>(
      context: context,
      builder: (BuildContext ctx) => CupertinoAlertDialog(
        title: const Text(
          '时间到，已自动交卷',
          style: TextStyle(
            fontFamily: kFontFamily,
            fontSize: 17,
            fontWeight: FontWeight.w600,
          ),
        ),
        content: const Padding(
          padding: EdgeInsets.only(top: 8),
          child: Text(
            '未作答的题按答错计入正确率。',
            style: TextStyle(
              fontFamily: kFontFamily,
              fontSize: 13,
              height: 1.4,
            ),
          ),
        ),
        actions: <Widget>[
          CupertinoDialogAction(
            onPressed: () => Navigator.of(ctx).pop(),
            child: const Text(
              '查看报告',
              style: TextStyle(
                fontFamily: kFontFamily,
                fontSize: 17,
                fontWeight: FontWeight.w600,
                color: AppColors.accent,
              ),
            ),
          ),
        ],
      ),
    );
  }

  Future<void> _confirmSubmit() async {
    if (_submitting) return;
    final int missing = _unansweredCount;
    final bool? ok = await showCupertinoDialog<bool>(
      context: context,
      builder: (BuildContext ctx) => CupertinoAlertDialog(
        title: const Text(
          '确定交卷？',
          style: TextStyle(
            fontFamily: kFontFamily,
            fontSize: 17,
            fontWeight: FontWeight.w600,
          ),
        ),
        content: Padding(
          padding: const EdgeInsets.only(top: 8),
          child: Text(
            missing > 0 ? '还有 $missing 题未作答，未答的题按答错计入。' : '全部题目已作答，交卷后立即生成报告。',
            style: const TextStyle(
              fontFamily: kFontFamily,
              fontSize: 13,
              height: 1.4,
            ),
          ),
        ),
        actions: <Widget>[
          CupertinoDialogAction(
            onPressed: () => Navigator.of(ctx).pop(false),
            child: const Text(
              '继续作答',
              style: TextStyle(fontFamily: kFontFamily, fontSize: 17),
            ),
          ),
          CupertinoDialogAction(
            isDestructiveAction: true,
            onPressed: () => Navigator.of(ctx).pop(true),
            child: const Text(
              '交卷',
              style: TextStyle(
                fontFamily: kFontFamily,
                fontSize: 17,
                fontWeight: FontWeight.w600,
              ),
            ),
          ),
        ],
      ),
    );
    if (ok == true) await _submit(auto: false);
  }

  Future<void> _confirmExit() async {
    if (_submitting) return;
    final bool? quit = await showCupertinoDialog<bool>(
      context: context,
      builder: (BuildContext ctx) => CupertinoAlertDialog(
        title: const Text(
          '退出模考？',
          style: TextStyle(
            fontFamily: kFontFamily,
            fontSize: 17,
            fontWeight: FontWeight.w600,
          ),
        ),
        content: const Padding(
          padding: EdgeInsets.only(top: 8),
          child: Text(
            '退出后这张卷仍是「未交卷」。已作答的内容会留在本机，但本轮还不支持续答，确定退出？',
            style: TextStyle(
              fontFamily: kFontFamily,
              fontSize: 13,
              height: 1.4,
            ),
          ),
        ),
        actions: <Widget>[
          CupertinoDialogAction(
            onPressed: () => Navigator.of(ctx).pop(false),
            child: const Text(
              '继续作答',
              style: TextStyle(fontFamily: kFontFamily, fontSize: 17),
            ),
          ),
          CupertinoDialogAction(
            isDestructiveAction: true,
            onPressed: () => Navigator.of(ctx).pop(true),
            child: const Text(
              '退出',
              style: TextStyle(
                fontFamily: kFontFamily,
                fontSize: 17,
                fontWeight: FontWeight.w600,
              ),
            ),
          ),
        ],
      ),
    );
    if (quit == true && mounted) {
      // PopScope 拦住了第一次 pop，这里先放开再 pop，避免死循环。
      setState(() => _allowPop = true);
      _ticker?.cancel();
      Navigator.of(context).pop();
    }
  }

  void _go(int delta) {
    final int next = _index + delta;
    if (next < 0 || next >= widget.questions.length) return;
    setState(() {
      // 记下方向，让 AnimatedSwitcher 往用户翻页的方向滑入
      _lastDirection = delta;
      _index = next;
    });
  }

  void _setAnswer(String value) {
    final String questionId = _current.questionId;
    setState(() {
      if (value.trim().isEmpty) {
        _answers.remove(questionId);
      } else {
        _answers[questionId] = value;
      }
    });
    // 落库用「原文」而不是 trim 后的值：文本题的首行缩进、空行都是作答的一部分。
    _stash(questionId, value);
  }

  @override
  Widget build(BuildContext context) {
    final bool limited = _deadline != null;
    return PopScope<Object?>(
      canPop: _allowPop,
      onPopInvokedWithResult: (bool didPop, Object? result) {
        if (didPop) return;
        _confirmExit();
      },
      child: CupertinoPageScaffold(
        backgroundColor: AppColors.groupedBackground,
        navigationBar: CupertinoNavigationBar(
          middle: _TitleBar(
            index: _index + 1,
            total: widget.questions.length,
            timeText: limited ? _formatRemaining(_remainingMs) : '不限时',
            urgent: limited && _isUrgent,
            blinkOn: _blinkOn,
          ),
          trailing: CupertinoButton(
            padding: EdgeInsets.zero,
            minimumSize: Size.zero,
            onPressed: _submitting ? null : _confirmSubmit,
            child: Text(
              _submitting ? '提交中…' : '交卷',
              style: TextStyle(
                fontFamily: kFontFamily,
                fontSize: 17,
                fontWeight: FontWeight.w600,
                color: _submitting ? AppColors.tertiaryLabel : AppColors.accent,
              ),
            ),
          ),
          // 必须不透明：CupertinoPageScaffold 仅在 shouldFullyObstruct（alpha==0xFF）
          // 时替 child 预留导航栏高度；半透明 + SafeArea(top:false) 会让题目正文
          // 被导航栏盖住（真机实测）。
          backgroundColor: AppColors.groupedBackground,
          border: const Border(
            bottom: BorderSide(color: AppColors.separator, width: 0.5),
          ),
        ),
        child: SafeArea(
          top: false,
          child: Column(
            children: <Widget>[
              if (_bannerError != null)
                Padding(
                  padding: const EdgeInsets.fromLTRB(
                    AppSpacing.page,
                    8,
                    AppSpacing.page,
                    0,
                  ),
                  child: _InlineError(
                    message: _bannerError!,
                    onRetry: () => _submit(auto: false),
                  ),
                ),
              Expanded(
                child: SingleChildScrollView(
                  physics: const BouncingScrollPhysics(
                    parent: AlwaysScrollableScrollPhysics(),
                  ),
                  padding: const EdgeInsets.fromLTRB(
                    AppSpacing.page,
                    12,
                    AppSpacing.page,
                    20,
                  ),
                  child: AnimatedSwitcher(
                    duration: AppDurations.countdown,
                    switchInCurve: Curves.easeOutCubic,
                    switchOutCurve: Curves.easeInCubic,
                    transitionBuilder: (Widget child, Animation<double> anim) {
                      // 按前进/后退方向做水平位移，避免「总是从右边滑进来」
                      final Animation<Offset> offset = Tween<Offset>(
                        begin: Offset(_lastDirection >= 0 ? 0.06 : -0.06, 0),
                        end: Offset.zero,
                      ).animate(anim);
                      return FadeTransition(
                        opacity: anim,
                        child: SlideTransition(position: offset, child: child),
                      );
                    },
                    child: KeyedSubtree(
                      key: ValueKey<int>(_index),
                      child: _QuestionBody(
                        index: _index,
                        total: widget.questions.length,
                        question: _current,
                        answer: _answers[_current.questionId] ?? '',
                        onAnswer: _setAnswer,
                      ),
                    ),
                  ),
                ),
              ),
              _Footer(
                index: _index,
                total: widget.questions.length,
                answered: List<bool>.generate(
                  widget.questions.length,
                  (int i) => (_answers[widget.questions[i].questionId] ?? '')
                      .trim()
                      .isNotEmpty,
                ),
                onPrev: _index == 0 ? null : () => _go(-1),
                onNext:
                    _index >= widget.questions.length - 1 ? null : () => _go(1),
                onJump: (int i) {
                  if (i < 0 || i >= widget.questions.length) return;
                  setState(() {
                    if (i != _index) _lastDirection = i > _index ? 1 : -1;
                    _index = i;
                  });
                },
                onSubmit: _submitting ? null : _confirmSubmit,
                answeredCount: _answeredCount,
              ),
            ],
          ),
        ),
      ),
    );
  }

  /// 最近一次切题方向，供 AnimatedSwitcher 决定滑入方向。
  int _lastDirection = 1;
}

/// 顶部导航栏的中间标题：左「第 X / Y 题」，右剩余时间。
class _TitleBar extends StatelessWidget {
  const _TitleBar({
    required this.index,
    required this.total,
    required this.timeText,
    required this.urgent,
    required this.blinkOn,
  });

  final int index;
  final int total;
  final String timeText;
  final bool urgent;
  final bool blinkOn;

  @override
  Widget build(BuildContext context) {
    final Color timeColor = urgent ? AppColors.overdue : AppColors.label;
    return Row(
      mainAxisAlignment: MainAxisAlignment.center,
      mainAxisSize: MainAxisSize.min,
      children: <Widget>[
        Text(
          '第 $index/$total 题',
          style: const TextStyle(
            fontFamily: kFontFamily,
            fontSize: 16,
            fontWeight: FontWeight.w600,
            color: AppColors.label,
          ),
        ),
        const SizedBox(width: 10),
        AnimatedOpacity(
          duration: const Duration(milliseconds: 400),
          opacity: urgent && !blinkOn ? 0.35 : 1,
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: <Widget>[
              Icon(
                CupertinoIcons.timer,
                size: 14,
                color: timeColor,
              ),
              const SizedBox(width: 3),
              Text(
                timeText,
                style: TextStyle(
                  fontFamily: kFontFamily,
                  fontSize: 15,
                  fontWeight: FontWeight.w600,
                  color: timeColor,
                  // 等宽数字：每秒变化时宽度不抖
                  fontFeatures: const <FontFeature>[FontFeature.tabularFigures()],
                ),
              ),
            ],
          ),
        ),
      ],
    );
  }
}

/// 一题的内容区（题干 + 选项 / 输入框）。
class _QuestionBody extends StatelessWidget {
  const _QuestionBody({
    required this.index,
    required this.total,
    required this.question,
    required this.answer,
    required this.onAnswer,
  });

  final int index;
  final int total;
  final MockQuestion question;
  final String answer;
  final ValueChanged<String> onAnswer;

  @override
  Widget build(BuildContext context) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: <Widget>[
        Row(
          children: <Widget>[
            _TinyBadge(
              // ★ m42080：原来只特判 choice，其余（如 fill）直接吐英文 key。
              //   改走 questionTypeLabel 统一标签，与题库/练习页一致。
              text: question.isSubjective
                  ? '主观题'
                  : questionTypeLabel(question.type),
            ),
            if (question.difficulty != null) ...<Widget>[
              const SizedBox(width: 6),
              _TinyBadge(text: _difficultyLabel(question.difficulty!), muted: true),
            ],
            const Spacer(),
            Text(
              '${index + 1} / $total',
              style: const TextStyle(
                fontFamily: kFontFamily,
                fontSize: 12,
                color: AppColors.tertiaryLabel,
              ),
            ),
          ],
        ),
        const SizedBox(height: 10),
        Container(
          width: double.infinity,
          padding: const EdgeInsets.all(AppSpacing.cardPadding),
          decoration: BoxDecoration(
            color: AppColors.card,
            borderRadius: BorderRadius.circular(AppRadii.card),
          ),
          child: Text(
            question.stem,
            style: const TextStyle(
              fontFamily: kFontFamily,
              fontSize: 17,
              height: 1.5,
              color: AppColors.label,
            ),
          ),
        ),
        const SizedBox(height: AppSpacing.cardGap),
        if (question.wantsFreeText)
          _FreeTextAnswer(answer: answer, onChanged: onAnswer)
        else
          _ChoiceAnswer(
            options: question.options,
            answer: answer,
            onChanged: onAnswer,
          ),
      ],
    );
  }

  static String _difficultyLabel(String d) => switch (d) {
        'easy' => '简单',
        'medium' => '中等',
        'hard' => '困难',
        _ => d,
      };
}

/// 选择题的选项列表（单选，选中态 = 边框 + 背景）。
class _ChoiceAnswer extends StatelessWidget {
  const _ChoiceAnswer({
    required this.options,
    required this.answer,
    required this.onChanged,
  });

  final List<MockOption> options;
  final String answer;
  final ValueChanged<String> onChanged;

  @override
  Widget build(BuildContext context) {
    if (options.isEmpty) {
      // 题型是 choice 但题库没给 options（脏数据）：退回自由输入，避免空白页
      return _FreeTextAnswer(answer: answer, onChanged: onChanged);
    }
    return Column(
      children: options.map((MockOption o) {
        final bool active = answer.trim().toUpperCase() == o.key.toUpperCase();
        return Padding(
          padding: const EdgeInsets.only(bottom: 10),
          child: GestureDetector(
            behavior: HitTestBehavior.opaque,
            onTap: () => onChanged(active ? '' : o.key),
            child: AnimatedContainer(
              duration: AppDurations.countdown,
              curve: Curves.easeInOut,
              width: double.infinity,
              padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 13),
              decoration: BoxDecoration(
                color: active
                    ? AppColors.accent.withValues(alpha: 0.08)
                    : AppColors.card,
                borderRadius: BorderRadius.circular(AppRadii.card - 4),
                border: Border.all(
                  color: active ? AppColors.accent : AppColors.separator,
                  width: active ? 1.5 : 0.5,
                ),
              ),
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: <Widget>[
                  _OptionKey(keyText: o.key, active: active),
                  const SizedBox(width: 10),
                  Expanded(
                    child: Text(
                      o.text,
                      style: TextStyle(
                        fontFamily: kFontFamily,
                        fontSize: 15,
                        height: 1.4,
                        color: active ? AppColors.accent : AppColors.label,
                      ),
                    ),
                  ),
                  if (active)
                    const Icon(
                      CupertinoIcons.check_mark_circled_solid,
                      size: 18,
                      color: AppColors.accent,
                    ),
                ],
              ),
            ),
          ),
        );
      }).toList(growable: false),
    );
  }
}

class _OptionKey extends StatelessWidget {
  const _OptionKey({required this.keyText, required this.active});

  final String keyText;
  final bool active;

  @override
  Widget build(BuildContext context) {
    return Container(
      width: 24,
      height: 24,
      alignment: Alignment.center,
      decoration: BoxDecoration(
        color: active ? AppColors.accent : AppColors.groupedBackground,
        borderRadius: BorderRadius.circular(6),
      ),
      child: Text(
        keyText,
        style: TextStyle(
          fontFamily: kFontFamily,
          fontSize: 13,
          fontWeight: FontWeight.w600,
          color: active ? CupertinoColors.white : AppColors.secondaryLabel,
        ),
      ),
    );
  }
}

/// 主观题 / 非选择题的作答框。
class _FreeTextAnswer extends StatefulWidget {
  const _FreeTextAnswer({required this.answer, required this.onChanged});

  final String answer;
  final ValueChanged<String> onChanged;

  @override
  State<_FreeTextAnswer> createState() => _FreeTextAnswerState();
}

class _FreeTextAnswerState extends State<_FreeTextAnswer> {
  late final TextEditingController _controller =
      TextEditingController(text: widget.answer);

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return Container(
      decoration: BoxDecoration(
        color: AppColors.card,
        borderRadius: BorderRadius.circular(AppRadii.card - 4),
        border: Border.all(color: AppColors.separator, width: 0.5),
      ),
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
      child: CupertinoTextField.borderless(
        controller: _controller,
        placeholder: '在此作答（主观题不参与自动判分）',
        placeholderStyle: const TextStyle(
          fontFamily: kFontFamily,
          fontSize: 15,
          color: AppColors.tertiaryLabel,
        ),
        style: const TextStyle(
          fontFamily: kFontFamily,
          fontSize: 15,
          height: 1.45,
          color: AppColors.label,
        ),
        maxLines: 6,
        minLines: 4,
        padding: EdgeInsets.zero,
        onChanged: widget.onChanged,
      ),
    );
  }
}

/// 底部：上一题 / 题目点阵 / 下一题 + 交卷。
class _Footer extends StatelessWidget {
  const _Footer({
    required this.index,
    required this.total,
    required this.answered,
    required this.onPrev,
    required this.onNext,
    required this.onJump,
    required this.onSubmit,
    required this.answeredCount,
  });

  final int index;
  final int total;
  final List<bool> answered;
  final VoidCallback? onPrev;
  final VoidCallback? onNext;
  final ValueChanged<int> onJump;
  final VoidCallback? onSubmit;
  final int answeredCount;

  @override
  Widget build(BuildContext context) {
    return Container(
      decoration: const BoxDecoration(
        color: AppColors.card,
        border: Border(top: BorderSide(color: AppColors.separator, width: 0.5)),
      ),
      padding: const EdgeInsets.fromLTRB(AppSpacing.page, 10, AppSpacing.page, 8),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: <Widget>[
          // 点阵：已答实心、未答描边；点一下直接跳题（50 题时靠 Wrap 换行）
          Wrap(
            spacing: 8,
            runSpacing: 8,
            alignment: WrapAlignment.center,
            children: List<Widget>.generate(total, (int i) {
              final bool done = answered[i];
              final bool active = i == index;
              return GestureDetector(
                onTap: () => onJump(i),
                child: Container(
                  width: 22,
                  height: 22,
                  alignment: Alignment.center,
                  decoration: BoxDecoration(
                    color: done
                        ? AppColors.accent.withValues(alpha: 0.14)
                        : CupertinoColors.transparent,
                    borderRadius: BorderRadius.circular(6),
                    border: Border.all(
                      color: active
                          ? AppColors.accent
                          : (done ? AppColors.accent.withValues(alpha: 0.5) : AppColors.separator),
                      width: active ? 1.5 : 0.5,
                    ),
                  ),
                  child: Text(
                    '${i + 1}',
                    style: TextStyle(
                      fontFamily: kFontFamily,
                      fontSize: 11,
                      fontWeight: active ? FontWeight.w700 : FontWeight.w400,
                      color: done || active ? AppColors.accent : AppColors.tertiaryLabel,
                      fontFeatures: const <FontFeature>[FontFeature.tabularFigures()],
                    ),
                  ),
                ),
              );
            }),
          ),
          const SizedBox(height: 10),
          Row(
            children: <Widget>[
              Expanded(
                child: CupertinoButton(
                  padding: const EdgeInsets.symmetric(vertical: 10),
                  color: AppColors.groupedBackground,
                  borderRadius: BorderRadius.circular(AppRadii.chip + 4),
                  onPressed: onPrev,
                  child: const Row(
                    mainAxisAlignment: MainAxisAlignment.center,
                    children: <Widget>[
                      Icon(CupertinoIcons.chevron_left, size: 16, color: AppColors.label),
                      SizedBox(width: 4),
                      Text(
                        '上一题',
                        style: TextStyle(
                          fontFamily: kFontFamily,
                          fontSize: 15,
                          fontWeight: FontWeight.w500,
                          color: AppColors.label,
                        ),
                      ),
                    ],
                  ),
                ),
              ),
              const SizedBox(width: 10),
              Expanded(
                child: CupertinoButton(
                  padding: const EdgeInsets.symmetric(vertical: 10),
                  color: AppColors.groupedBackground,
                  borderRadius: BorderRadius.circular(AppRadii.chip + 4),
                  onPressed: onNext,
                  child: Row(
                    mainAxisAlignment: MainAxisAlignment.center,
                    children: <Widget>[
                      Text(
                        '下一题',
                        style: TextStyle(
                          fontFamily: kFontFamily,
                          fontSize: 15,
                          fontWeight: FontWeight.w500,
                          color: onNext == null
                              ? AppColors.tertiaryLabel
                              : AppColors.label,
                        ),
                      ),
                      const SizedBox(width: 4),
                      Icon(
                        CupertinoIcons.chevron_right,
                        size: 16,
                        color: onNext == null
                            ? AppColors.tertiaryLabel
                            : AppColors.label,
                      ),
                    ],
                  ),
                ),
              ),
            ],
          ),
          const SizedBox(height: 8),
          SizedBox(
            width: double.infinity,
            child: CupertinoButton(
              color: AppColors.accent,
              borderRadius: BorderRadius.circular(AppRadii.chip + 4),
              padding: const EdgeInsets.symmetric(vertical: 12),
              onPressed: onSubmit,
              child: Text(
                '交卷（已答 $answeredCount / $total）',
                style: const TextStyle(
                  fontFamily: kFontFamily,
                  fontSize: 16,
                  fontWeight: FontWeight.w600,
                  color: CupertinoColors.white,
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }
}

class _TinyBadge extends StatelessWidget {
  const _TinyBadge({required this.text, this.muted = false});

  final String text;
  final bool muted;

  @override
  Widget build(BuildContext context) {
    final Color c = muted ? AppColors.secondaryLabel : AppColors.accent;
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
      decoration: BoxDecoration(
        color: c.withValues(alpha: 0.10),
        borderRadius: BorderRadius.circular(AppRadii.chip),
      ),
      child: Text(
        text,
        style: TextStyle(
          fontFamily: kFontFamily,
          fontSize: 11,
          fontWeight: FontWeight.w600,
          color: c,
        ),
      ),
    );
  }
}

/// 顶部内联错误条（交卷失败时用）。
class _InlineError extends StatelessWidget {
  const _InlineError({required this.message, required this.onRetry});

  final String message;
  final VoidCallback onRetry;

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
      decoration: BoxDecoration(
        color: AppColors.overdue.withValues(alpha: 0.10),
        borderRadius: BorderRadius.circular(AppRadii.chip + 2),
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          const Padding(
            padding: EdgeInsets.only(top: 1),
            child: Icon(
              CupertinoIcons.exclamationmark_triangle_fill,
              size: 15,
              color: AppColors.overdue,
            ),
          ),
          const SizedBox(width: 6),
          Expanded(
            child: Text(
              message,
              style: const TextStyle(
                fontFamily: kFontFamily,
                fontSize: 13,
                height: 1.4,
                color: AppColors.label,
              ),
            ),
          ),
          CupertinoButton(
            padding: EdgeInsets.zero,
            minimumSize: Size.zero,
            onPressed: onRetry,
            child: const Text(
              '重试',
              style: TextStyle(
                fontFamily: kFontFamily,
                fontSize: 13,
                fontWeight: FontWeight.w600,
                color: AppColors.accent,
              ),
            ),
          ),
        ],
      ),
    );
  }
}
