// 练习结果页（练习 R1 · 任务 C3）。
//
// 职责：展示本次练习的分数、错题与对题，并提供「去归因」入口。
//
// ── 三条设计决定 ──────────────────────────────────────────────────────────
// 1) **统计以服务端为准**：页面顶部的 correct/total/accuracy 用
//    `POST /practice-sessions` 返回值，不用客户端本地算的 —— 服务端才是
//    真正的账本（本地判分只是为了让用户立刻看到反馈）。
// 2) **错题可一键归因**：错题卡上的「去归因」直接跳建单页，
//    并把 question_id 与「练习中未掌握」预填进去 —— 用户不用再选一次题、
//    也不用重写错因。这一步是练习模式与缺陷单闭环的接口。
// 3) **对题折叠**：对题没有错因要写，默认折叠，只给一个「已答对 N 道」的
//    概要。练习 R2 在展开后的每道对题上加了「已掌握 / 未掌握」标记按钮 ——
//    用户答对之后最想做的事就是「记住了」，让这一步立刻落地。
//
// ── 本地轮次（任务 D1 / 阶段2b-2）───────────────────────────────────────────
// 4) **全部落本地**：练习会话、掌握度、缺陷单都写本机 SQLite，彻底不调云端
//    practice/question/defect 接口。统计按「submitResult → localSubmit → 现算」取。
// 5) **question_id 需解析**：练习里的 id 可能是 server_id 或 local_id，
//    写 mastery 前统一解析成 questions.local_id。
import 'package:flutter/cupertino.dart';

import '../api/defect_api.dart' show kPracticeDefaultErrorLayer;
import '../api/practice_api.dart';
import '../config/api_config.dart';
import '../local/grading_engine.dart'
    show
        AnswerSpec,
        BlankGrade,
        GradeMeta,
        GradeResult,
        PointGrade,
        applyManualHits,
        parseAnswerSpec,
        parseGradeMeta;
import '../local/local.dart'
    show
        AttemptsDao,
        DefectTicketsDao,
        kLocalDataRevision,
        loadDefectTicketById,
        LocalDb,
        LocalPracticeSubmit,
        QuestionDao,
        WriteQueue;
import '../logging/app_logger.dart' show AppLogger;
import '../theme/app_theme.dart';
import 'defect_create_page.dart';
import 'defect_detail_page.dart';

class PracticeResultPage extends StatefulWidget {
  const PracticeResultPage({
    super.key,
    required this.sessionId,
    required this.questions,
    required this.states,
    this.submitResult,
    this.localSubmit,
    required this.source,
    this.subjectId,
    this.knowledgeNodeId,
    this.examProfileId,
    this.subjectName,
    this.localOnlyQuestionIds = const <String>{},
  });

  /// 本轮会话 id。云端轮次是服务端给的 uuid；本地轮次是
  /// `local-<uuid>`（见 `newLocalSessionId`），两者都不要当外键用。
  final String sessionId;
  final List<PracticeQuestion> questions;
  final List<PracticeLocalAnswer> states;

  /// 云端 `POST /practice-sessions` 的返回值。本地轮次没有它，为 null。
  final PracticeSubmitResult? submitResult;

  /// 本地汇总（`submitPracticeLocally`）。云端轮次没有它，为 null。
  ///
  /// 为什么两个字段并存而不是让调用方自己 `toSubmitResult()` 再塞进
  /// [submitResult]：结果页要能分辨「这条成绩是云端账本里的」还是
  /// 「只在本地算的」，两者在提示文案与可用的操作上都不同。
  final LocalPracticeSubmit? localSubmit;

  final PracticeSource source;
  final String? subjectId;
  final String? knowledgeNodeId;
  final String? examProfileId;
  final String? subjectName;

  /// 「只在本机、云端没有」的题 id（抽题时 `isLocalOnly` 的那批）。
  ///
  /// 空集合 = 纯云端轮次，所有写操作照旧；非空则本页对命中的题降级处理。
  final Set<String> localOnlyQuestionIds;

  @override
  State<PracticeResultPage> createState() => _PracticeResultPageState();
}

class _PracticeResultPageState extends State<PracticeResultPage> {
  bool _showRight = false;

  /// 提交时的作答快照。需要可替换：人工改判后要把对应条目的 isCorrect
  /// 与 grade_meta 换成新副本，_wrong / _right / _unjudged 会自动换组。
  late List<PracticeLocalAnswer> _answers;

  @override
  void initState() {
    super.initState();
    _answers = List<PracticeLocalAnswer>.from(widget.states);
    _prefetchAttributedTickets();
    kLocalDataRevision.addListener(_onRevision);
  }

  @override
  void dispose() {
    kLocalDataRevision.removeListener(_onRevision);
    super.dispose();
  }

  /// 阶段6-B B3：预取每题最近缺陷单 id。徽标只是附加信息，查询失败静默吞掉。
  Future<void> _prefetchAttributedTickets() async {
    try {
      final db = await LocalDb.instance.database;
      for (final PracticeLocalAnswer a in _answers) {
        final String? id = await _defectTicketsDao.latestTicketIdByQuestion(
          db,
          kDemoUserId,
          a.questionId,
        );
        _attributedTicket[a.questionId] = id;
      }
      if (mounted) setState(() {});
    } catch (_) {
      // 徽标查询失败不影响结果页主体。
    }
  }

  void _onRevision() {
    _prefetchAttributedTickets();
  }

  /// 阶段6-B B3：点「已归因」徽标跳缺陷单详情。
  Future<void> _openAttributedTicket(String ticketId) async {
    try {
      final ticket = await loadDefectTicketById(kDemoUserId, ticketId);
      if (ticket == null || !mounted) return;
      await Navigator.of(context).push<void>(
        appRoute<void>(context, DefectDetailPage(ticket: ticket)),
      );
    } catch (_) {
      // 跳转失败不挡页。
    }
  }

  /// 阶段6-B B3：每题 title 行右侧的「已归因」徽标；无单时返回空占位。
  Widget _attributedBadge(PracticeLocalAnswer a) {
    if (!_attributedTicket.containsKey(a.questionId)) {
      return const SizedBox.shrink();
    }
    final String? ticketId = _attributedTicket[a.questionId];
    if (ticketId == null) return const SizedBox.shrink();
    return GestureDetector(
      onTap: () => _openAttributedTicket(ticketId),
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
        decoration: BoxDecoration(
          color: AppColors.accent.withValues(alpha: 0.12),
          borderRadius: BorderRadius.circular(AppRadii.chip),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: <Widget>[
            const Icon(
              CupertinoIcons.checkmark_seal_fill,
              size: 12,
              color: AppColors.accent,
            ),
            const SizedBox(width: 4),
            const Text(
              '已归因',
              style: TextStyle(
                fontFamily: kFontFamily,
                fontSize: 11,
                fontWeight: FontWeight.w600,
                color: AppColors.accent,
              ),
            ),
          ],
        ),
      ),
    );
  }

  /// 正在改判中的题（防重复点）。
  final Set<String> _regrading = <String>{};

  static const AttemptsDao _attemptsDao = AttemptsDao();

  /// 掌握度标记（练习 R2）：question_id → true(已掌握) / false(未掌握)。
  ///
  /// 初始为空 —— 页面刚进来时并不预取掌握度（那要多发一次列表请求），
  /// 用户点按钮时才知道真值。标记成功的题会写进这里，按钮状态立刻变。
  final Map<String, bool> _mastery = <String, bool>{};

  /// 阶段6-B B3：已归因徽标缓存 question wire id → 最近缺陷单 id（server_id ?? local_id）。
  /// 键存在但值为 null 表示查过且没有单；键不存在表示还没查。
  final Map<String, String?> _attributedTicket = <String, String?>{};

  static const DefectTicketsDao _defectTicketsDao = DefectTicketsDao();

  /// 正在标记中的题（防止重复点）。
  final Set<String> _marking = <String>{};

  /// questions 表 DAO（setMastery 是实例方法）。
  static const QuestionDao _questionDao = QuestionDao();

  bool get _isLocalRound => widget.localOnlyQuestionIds.isNotEmpty;

  /// question_id 可能是 server_id，也可能是 local_id；统一解析成本机
  /// questions.local_id，才能写 mastery / 缺陷单快照。
  Future<String?> _resolveQuestionLocalId(String questionId) async {
    final db = await LocalDb.instance.database;
    final List<Map<String, Object?>> rows = await db.query(
      'questions',
      columns: const <String>['local_id'],
      where: 'local_id = ? OR server_id = ?',
      whereArgs: <Object?>[questionId, questionId],
      limit: 1,
    );
    return rows.isEmpty ? null : '${rows.first['local_id']}';
  }

  /// 本页要展示的统计，三个来源按优先级取：
  /// 云端返回值 → 本地汇总 → 从 [widget.states] 现算。
  ///
  /// 为什么第三档也要留：本地轮次不进 `POST /practice-sessions`，万一调用方
  /// 只传了 states（比如以后的历史详情页），页面也不该因为拿不到
  /// `PracticeSubmitResult` 就白屏。正确率公式与 `submitPracticeLocally`
  /// 和后端三处必须一致（`round(correct / total * 1000) / 10`），否则同一场
  /// 练习在不同入口会显示出两个数。
  PracticeSubmitResult get _result {
    final PracticeSubmitResult? fromCloud = widget.submitResult;
    if (fromCloud != null) return fromCloud;
    final LocalPracticeSubmit? fromLocal = widget.localSubmit;
    if (fromLocal != null) {
      return fromLocal.toSubmitResult(sessionId: widget.sessionId);
    }
    final int total = _answers.length;
    final int correct = _right.length;
    return PracticeSubmitResult(
      sessionId: widget.sessionId,
      total: total,
      correct: correct,
      wrong: _wrong.length,
      unjudged: _unjudged.length,
      accuracy: total > 0 ? (correct / total * 1000).round() / 10 : 0.0,
      createdAt: null,
    );
  }

  PracticeQuestion _questionOf(String questionId) {
    for (final PracticeQuestion q in widget.questions) {
      if (q.id == questionId) return q;
    }
    return const PracticeQuestion(id: '', stem: '', type: '');
  }

  List<PracticeLocalAnswer> get _wrong {
    return _answers
        .where((PracticeLocalAnswer a) => a.isCorrect == false)
        .toList(growable: false);
  }

  List<PracticeLocalAnswer> get _right {
    return _answers
        .where((PracticeLocalAnswer a) => a.isCorrect == true)
        .toList(growable: false);
  }

  List<PracticeLocalAnswer> get _unjudged {
    return _answers
        .where((PracticeLocalAnswer a) => a.isCorrect == null)
        .toList(growable: false);
  }

  /// 人工改判：把整题对错与 grade_meta 快照写回 attempts。
  ///
  /// 结果页只有提交时的内存快照，attempts.local_id 需按
  /// session_id + question_id + answer_text 反查；写回后替换内存副本。
  Future<void> _regrade(PracticeLocalAnswer a, bool newCorrect) async {
    final String key = "${a.questionId}|${a.userAnswer ?? ''}";
    if (_regrading.contains(key)) return;
    setState(() => _regrading.add(key));
    try {
      final db = await LocalDb.instance.database;
      final String? localId = await _attemptsDao.findAttemptLocalId(
        db,
        widget.sessionId,
        a.questionId,
        answerText: a.userAnswer,
      );
      if (localId == null) {
        _showMessage('改判失败', '本机找不到这道作答记录，无法写回判定。');
        return;
      }

      final PracticeQuestion q = _questionOf(a.questionId);
      final AnswerSpec? spec = parseAnswerSpec(q.answerSpec);
      // 没有 grade_meta 的老记录 / 公共题：造一条最小快照作为 base，
      // 让 applyManualHits 有可改的逐空（或逐要点）粒度。
      final GradeMeta baseMeta =
          parseGradeMeta(a.gradeMeta) ??
          GradeMeta(
            gradedBy: 'auto',
            specFingerprint: spec?.fingerprint ?? '',
            blanks: q.type == 'short_answer'
                ? const <BlankGrade>[]
                : <BlankGrade>[
                    BlankGrade(
                      hit: a.isCorrect == true,
                      expected: '',
                      actual: a.userAnswer ?? '',
                    ),
                  ],
            points: q.type == 'short_answer'
                ? <PointGrade>[PointGrade(key: '', hit: a.isCorrect == true)]
                : const <PointGrade>[],
          );
      final GradeResult base = GradeResult(
        isCorrect: a.isCorrect,
        meta: baseMeta,
      );
      final GradeResult graded = applyManualHits(
        base: base,
        type: q.type,
        spec: spec,
        blankHits: List<bool>.filled(baseMeta.blanks.length, newCorrect),
        pointHits: List<bool>.filled(baseMeta.points.length, newCorrect),
      );
      // 主观题 / 无 rubric 等退化规格下引擎算不出用户指定判定，
      // 以显式点击为准；快照仍保留 graded_by=manual 与逐空命中标志。
      final GradeResult finalResult = graded.isCorrect == newCorrect
          ? graded
          : GradeResult(
              isCorrect: newCorrect,
              meta: graded.meta,
              hit: graded.hit,
              total: graded.total,
              hint: graded.hint,
            );

      await _attemptsDao.updateVerdict(
        db,
        localId,
        isCorrect: finalResult.isCorrect,
        gradeMeta: finalResult.meta.toJson(),
      );
      kLocalDataRevision.value++;
      if (!mounted) return;
      setState(() {
        final int i = _answers.indexWhere(
          (PracticeLocalAnswer x) =>
              x.questionId == a.questionId && x.userAnswer == a.userAnswer,
        );
        if (i >= 0) {
          _answers[i] = PracticeLocalAnswer(
            questionId: a.questionId,
            userAnswer: a.userAnswer,
            correctAnswer: a.correctAnswer,
            isCorrect: finalResult.isCorrect,
            hasAnswer: a.hasAnswer,
            gradeMeta: finalResult.meta.toJson(),
          );
        }
      });
    } catch (e) {
      if (!mounted) return;
      _showMessage('改判失败', '$e');
    } finally {
      if (mounted) setState(() => _regrading.remove(key));
    }
  }

  /// 单题「判对 / 判错」行（错题、未判定、对题共用）。
  Widget _buildRegradeRow(PracticeLocalAnswer a) {
    final bool busy = _regrading.contains(
      "${a.questionId}|${a.userAnswer ?? ''}",
    );
    if (busy) {
      return const Row(
        children: <Widget>[
          CupertinoActivityIndicator(radius: 7),
          SizedBox(width: 8),
          Text(
            '改判中…',
            style: TextStyle(
              fontFamily: kFontFamily,
              fontSize: 12,
              color: AppColors.secondaryLabel,
            ),
          ),
        ],
      );
    }
    return Row(
      children: <Widget>[
        _masteryButton(
          label: '判对',
          color: AppColors.normal,
          onPressed: () => _regrade(a, true),
        ),
        const SizedBox(width: 8),
        _masteryButton(
          label: '判错',
          color: AppColors.overdue,
          onPressed: () => _regrade(a, false),
        ),
      ],
    );
  }

  /// 「去归因」：跳建单页，把题目和错因预填好。
  Future<void> _goAttribute(PracticeLocalAnswer a) async {
    // 阶段3 起建单/归因全本地（WriteQueue.enqueueCreateDefect），question_id
    // 一律用 questions.local_id，离线导入的本地题同样可以归因，不再拦截。
    final PracticeQuestion q = _questionOf(a.questionId);
    if (widget.examProfileId == null ||
        widget.subjectId == null ||
        widget.subjectName == null) {
      _showMessage(
        '还不能建单',
        '这次练习没有关联科目。先在「考试配置」里给科目建好考点，'
            '再来这里把错题归因。',
      );
      return;
    }
    await Navigator.of(context).push<void>(
      appRoute<void>(
        context,
        DefectCreatePage(
          examProfileId: widget.examProfileId!,
          subjectId: widget.subjectId!,
          subjectName: widget.subjectName!,
          initialQuestionId: a.questionId,
          initialErrorCause: '练习中未掌握',
          initialQType: q.stem.isEmpty ? null : q.stem,
        ),
      ),
    );
  }

  /// 「标记已掌握」（练习 R2）：直接写本地 questions.mastery = 1。
  Future<void> _markMastered(PracticeLocalAnswer a) async {
    if (_marking.contains(a.questionId)) return;
    setState(() => _marking.add(a.questionId));
    try {
      final String? localId = await _resolveQuestionLocalId(a.questionId);
      if (localId == null) {
        _showMessage('标记失败', '本机题库里找不到这道题，无法写入掌握状态。');
        return;
      }
      final db = await LocalDb.instance.database;
      await _questionDao.setMastery(db, localId, true);
      kLocalDataRevision.value++;
      if (!mounted) return;
      setState(() => _mastery[a.questionId] = true);
    } catch (e) {
      if (!mounted) return;
      _showMessage('标记失败', '$e');
    } finally {
      if (mounted) setState(() => _marking.remove(a.questionId));
    }
  }

  /// 「标记未掌握」：确认后写本地 mastery=false，并入队一条缺陷单。
  Future<void> _markUnmastered(PracticeLocalAnswer a) async {
    if (_marking.contains(a.questionId)) return;
    final PracticeQuestion q = _questionOf(a.questionId);
    final bool ok = await _confirm(
      '将创建一条缺陷单，并标记该题未掌握',
      '这道题会进入你的「未掌握」列表，并自动建一条缺陷单。\n'
          '之后可以在缺陷单里补充具体错因。',
    );
    if (!ok || !mounted) return;

    setState(() => _marking.add(a.questionId));
    try {
      final String? localId = await _resolveQuestionLocalId(a.questionId);
      if (localId == null) {
        _showMessage('操作失败', '本机题库里找不到这道题，无法写入掌握状态。');
        return;
      }
      final db = await LocalDb.instance.database;
      await _questionDao.setMastery(db, localId, false);
      kLocalDataRevision.value++;
      await _createDefectForUnmastered(q, localId);
      if (!mounted) return;
      setState(() => _mastery[a.questionId] = false);
    } catch (e) {
      if (!mounted) return;
      _showMessage('操作失败', '$e');
    } finally {
      if (mounted) setState(() => _marking.remove(a.questionId));
    }
  }

  /// 给未掌握的题入队一条本地缺陷单（question_id 与 local_id 都带上）。
  Future<void> _createDefectForUnmastered(
    PracticeQuestion q,
    String questionLocalId,
  ) async {
    if (widget.examProfileId == null) {
      _showMessage('未标记', '这次练习没有关联考试配置，无法创建缺陷单。');
      return;
    }
    final queued = await WriteQueue.enqueueCreateDefect(
      userId: kDemoUserId,
      examProfileId: widget.examProfileId!,
      qType: q.stem.isEmpty ? '练习题' : q.stem,
      errorCause: '练习中未掌握，需复习',
      errorLayer: kPracticeDefaultErrorLayer,
      customReason: '',
      knowledgeNodeId: widget.knowledgeNodeId,
      priority: 'P1',
      questionId: q.id,
      questionLocalId: questionLocalId,
      actions: const <String>[],
    );
    AppLogger.instance.info(
      'LOCAL',
      '练习未掌握入队 createDefect op_id=${queued.opId}'
          '（本地 status=${queued.status}）',
    );
    kLocalDataRevision.value++;
  }

  /// 「全部标记已掌握」：把展开后的对题批量写本地 mastery=true。
  Future<void> _markAllMastered() async {
    final List<PracticeLocalAnswer> pending = _right
        .where(
          (PracticeLocalAnswer a) =>
              _mastery[a.questionId] == null &&
              _questionOf(a.questionId).isMine,
        )
        .toList(growable: false);
    if (pending.isEmpty) {
      _showMessage('无需标记', '本次答对的题都已经标为「已掌握」了。');
      return;
    }
    int ok = 0;
    int failed = 0;
    final db = await LocalDb.instance.database;
    for (final PracticeLocalAnswer a in pending) {
      try {
        final String? localId = await _resolveQuestionLocalId(a.questionId);
        if (localId == null) {
          failed += 1;
          continue;
        }
        await _questionDao.setMastery(db, localId, true);
        _mastery[a.questionId] = true;
        ok += 1;
      } catch (e) {
        failed += 1;
      }
    }
    if (ok > 0) kLocalDataRevision.value++;
    if (!mounted) return;
    setState(() {});
    if (failed == 0) {
      _showMessage('已标记', '已把 $ok 道答对的题标为「已掌握」。');
    } else {
      _showMessage('部分成功', '$ok 道已标记，$failed 道没成功。');
    }
  }

  /// 确认弹窗（返回 true 表示用户点了确认）。
  Future<bool> _confirm(String title, String message) async {
    final bool? result = await showCupertinoDialog<bool>(
      context: context,
      builder: (BuildContext ctx) => CupertinoAlertDialog(
        title: Text(title, style: const TextStyle(fontFamily: kFontFamily)),
        content: Text(
          message,
          style: const TextStyle(fontFamily: kFontFamily, fontSize: 14),
        ),
        actions: <Widget>[
          CupertinoDialogAction(
            onPressed: () => Navigator.of(ctx).pop(false),
            child: const Text('取消', style: TextStyle(fontFamily: kFontFamily)),
          ),
          CupertinoDialogAction(
            isDestructiveAction: true,
            onPressed: () => Navigator.of(ctx).pop(true),
            child: const Text('确定', style: TextStyle(fontFamily: kFontFamily)),
          ),
        ],
      ),
    );
    return result ?? false;
  }

  Future<void> _retry() async {
    // 「再练一次」：回到配置页重新抽题（题目是随机的，重抽更有意义）。
    Navigator.of(context).popUntil((Route<void> route) => route.isFirst);
  }

  void _showMessage(String title, String message) {
    showCupertinoDialog<void>(
      context: context,
      builder: (BuildContext ctx) => CupertinoAlertDialog(
        title: Text(title, style: const TextStyle(fontFamily: kFontFamily)),
        content: Text(
          message,
          style: const TextStyle(fontFamily: kFontFamily, fontSize: 14),
        ),
        actions: <Widget>[
          CupertinoDialogAction(
            onPressed: () => Navigator.of(ctx).pop(),
            child: const Text('知道了', style: TextStyle(fontFamily: kFontFamily)),
          ),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final PracticeSubmitResult r = _result;
    return CupertinoPageScaffold(
      backgroundColor: AppColors.groupedBackground,
      navigationBar: const CupertinoNavigationBar(
        middle: Text(
          '练习结果',
          style: TextStyle(fontFamily: kFontFamily, fontSize: 17),
        ),
        border: null,
      ),
      child: SafeArea(
        bottom: false,
        child: ListView(
          physics: const BouncingScrollPhysics(
            parent: AlwaysScrollableScrollPhysics(),
          ),
          padding: const EdgeInsets.fromLTRB(
            AppSpacing.page,
            16,
            AppSpacing.page,
            32,
          ),
          children: <Widget>[
            _buildScoreCard(r),
            if (_isLocalRound) ...<Widget>[
              const SizedBox(height: 12),
              _buildLocalRoundNote(),
            ],
            const SizedBox(height: 20),
            if (_wrong.isNotEmpty) ...<Widget>[
              _buildSectionTitle('错题（${_wrong.length}）'),
              const SizedBox(height: 8),
              ..._wrong.map(_buildWrongCard),
              const SizedBox(height: 16),
            ],
            if (_unjudged.isNotEmpty) ...<Widget>[
              _buildSectionTitle('未判定（${_unjudged.length}）'),
              const SizedBox(height: 8),
              _buildUnjudgedCard(),
              const SizedBox(height: 16),
            ],
            _buildSectionTitle('答对的题（${_right.length}）'),
            const SizedBox(height: 8),
            _buildRightCard(),
            if (_right.isNotEmpty) ...<Widget>[
              const SizedBox(height: 10),
              _buildBatchMasteryButton(),
              const SizedBox(height: 12),
            ],
            const SizedBox(height: 28),
            _buildBottomButtons(),
          ],
        ),
      ),
    );
  }

  Widget _buildScoreCard(PracticeSubmitResult r) {
    return Container(
      padding: const EdgeInsets.all(18),
      decoration: BoxDecoration(
        color: AppColors.card,
        borderRadius: BorderRadius.circular(AppRadii.card),
      ),
      child: Column(
        children: <Widget>[
          Text(
            '${r.accuracy.toStringAsFixed(1)}%',
            style: const TextStyle(
              fontFamily: kFontFamily,
              fontSize: 40,
              fontWeight: FontWeight.w700,
              color: AppColors.label,
            ),
          ),
          const SizedBox(height: 4),
          const Text(
            '本次练习正确率',
            style: TextStyle(
              fontFamily: kFontFamily,
              fontSize: 13,
              color: AppColors.secondaryLabel,
            ),
          ),
          const SizedBox(height: 16),
          Row(
            children: <Widget>[
              _scoreCell('答对', '${r.correct}', AppColors.normal),
              _scoreCell('答错', '${r.wrong}', AppColors.overdue),
              _scoreCell('未判定', '${r.unjudged}', AppColors.secondaryLabel),
              _scoreCell('总题数', '${r.total}', AppColors.label),
            ],
          ),
        ],
      ),
    );
  }

  /// 本地轮次的说明条：成绩有效，但别让用户以为「云端历史里有这条」。
  Widget _buildLocalRoundNote() {
    return Container(
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(
        color: AppColors.card,
        borderRadius: BorderRadius.circular(AppRadii.card),
      ),
      child: const Text(
        '本轮练习已保存在本地。成绩按本地判分计算；掌握度标记与缺陷单也都写入本机，'
        '联网后会随本地队列一起同步。',
        style: TextStyle(
          fontFamily: kFontFamily,
          fontSize: 13,
          height: 1.5,
          color: AppColors.secondaryLabel,
        ),
      ),
    );
  }

  Widget _scoreCell(String label, String value, Color color) {
    return Expanded(
      child: Column(
        children: <Widget>[
          Text(
            value,
            style: TextStyle(
              fontFamily: kFontFamily,
              fontSize: 22,
              fontWeight: FontWeight.w700,
              color: color,
            ),
          ),
          const SizedBox(height: 2),
          Text(
            label,
            style: const TextStyle(
              fontFamily: kFontFamily,
              fontSize: 12,
              color: AppColors.secondaryLabel,
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildSectionTitle(String text) {
    return Text(
      text,
      style: const TextStyle(
        fontFamily: kFontFamily,
        fontSize: 15,
        fontWeight: FontWeight.w600,
        color: AppColors.label,
      ),
    );
  }

  Widget _buildWrongCard(PracticeLocalAnswer a) {
    final PracticeQuestion q = _questionOf(a.questionId);
    return Padding(
      padding: const EdgeInsets.only(bottom: 10),
      child: Container(
        padding: const EdgeInsets.all(14),
        decoration: BoxDecoration(
          color: AppColors.card,
          borderRadius: BorderRadius.circular(AppRadii.card),
          border: Border.all(
            color: AppColors.overdue.withValues(alpha: 0.35),
            width: 0.5,
          ),
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: <Widget>[
            Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: <Widget>[
                Expanded(
                  child: Text(
                    q.stem,
                    style: const TextStyle(
                      fontFamily: kFontFamily,
                      fontSize: 15,
                      height: 1.5,
                      color: AppColors.label,
                    ),
                  ),
                ),
                const SizedBox(width: 8),
                _attributedBadge(a),
              ],
            ),
            const SizedBox(height: 10),
            _answerRow('你的答案', a.userAnswer, AppColors.overdue),
            if (a.correctAnswer != null && a.correctAnswer!.isNotEmpty)
              _answerRow('正确答案', a.correctAnswer, AppColors.normal),
            if (!a.hasAnswer)
              const Padding(
                padding: EdgeInsets.only(top: 6),
                child: Text(
                  '这道题没有标准答案（公共题），对错由你自己评。',
                  style: TextStyle(
                    fontFamily: kFontFamily,
                    fontSize: 12,
                    color: AppColors.secondaryLabel,
                  ),
                ),
              ),
            const SizedBox(height: 12),
            _buildRegradeRow(a),
            const SizedBox(height: 8),
            Align(
              alignment: Alignment.centerRight,
              child: CupertinoButton(
                padding: const EdgeInsets.symmetric(
                  horizontal: 14,
                  vertical: 8,
                ),
                color: AppColors.accent,
                borderRadius: BorderRadius.circular(AppRadii.chip + 4),
                onPressed: () => _goAttribute(a),
                child: const Text(
                  '去归因',
                  style: TextStyle(
                    fontFamily: kFontFamily,
                    fontSize: 14,
                    fontWeight: FontWeight.w600,
                    color: CupertinoColors.white,
                  ),
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _answerRow(String label, String? value, Color color) {
    return Padding(
      padding: const EdgeInsets.only(bottom: 4),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          Text(
            '$label：',
            style: const TextStyle(
              fontFamily: kFontFamily,
              fontSize: 13,
              color: AppColors.secondaryLabel,
            ),
          ),
          Text(
            (value == null || value.isEmpty) ? '未作答' : value,
            style: TextStyle(
              fontFamily: kFontFamily,
              fontSize: 13,
              fontWeight: FontWeight.w600,
              color: (value == null || value.isEmpty)
                  ? AppColors.tertiaryLabel
                  : color,
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildUnjudgedCard() {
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
            '这些题没有作答，或公共题还没自评对错，因此不计入正确率。现在也可以直接改判。',
            style: TextStyle(
              fontFamily: kFontFamily,
              fontSize: 13,
              height: 1.5,
              color: AppColors.secondaryLabel,
            ),
          ),
          ..._unjudged.map((PracticeLocalAnswer a) {
            final PracticeQuestion q = _questionOf(a.questionId);
            return Padding(
              padding: const EdgeInsets.only(top: 10),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: <Widget>[
                  Row(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: <Widget>[
                      Expanded(
                        child: Text(
                          q.stem,
                          style: const TextStyle(
                            fontFamily: kFontFamily,
                            fontSize: 13,
                            height: 1.5,
                            color: AppColors.label,
                          ),
                        ),
                      ),
                      const SizedBox(width: 8),
                      _attributedBadge(a),
                    ],
                  ),
                  const SizedBox(height: 4),
                  _answerRow('你的答案', a.userAnswer, AppColors.secondaryLabel),
                  const SizedBox(height: 8),
                  _buildRegradeRow(a),
                ],
              ),
            );
          }),
        ],
      ),
    );
  }

  Widget _buildRightCard() {
    if (_right.isEmpty) {
      return Container(
        padding: const EdgeInsets.all(14),
        decoration: BoxDecoration(
          color: AppColors.card,
          borderRadius: BorderRadius.circular(AppRadii.card),
        ),
        child: const Text(
          '这次没有答对的题。',
          style: TextStyle(
            fontFamily: kFontFamily,
            fontSize: 13,
            color: AppColors.secondaryLabel,
          ),
        ),
      );
    }
    return Container(
      decoration: BoxDecoration(
        color: AppColors.card,
        borderRadius: BorderRadius.circular(AppRadii.card),
      ),
      child: Column(
        children: <Widget>[
          GestureDetector(
            behavior: HitTestBehavior.opaque,
            onTap: () => setState(() => _showRight = !_showRight),
            child: Padding(
              padding: const EdgeInsets.all(14),
              child: Row(
                children: <Widget>[
                  const Expanded(
                    child: Text(
                      '展开查看答对的题',
                      style: TextStyle(
                        fontFamily: kFontFamily,
                        fontSize: 14,
                        color: AppColors.label,
                      ),
                    ),
                  ),
                  Icon(
                    _showRight
                        ? CupertinoIcons.chevron_up
                        : CupertinoIcons.chevron_down,
                    size: 18,
                    color: AppColors.secondaryLabel,
                  ),
                ],
              ),
            ),
          ),
          if (_showRight)
            ..._right.map((PracticeLocalAnswer a) {
              final PracticeQuestion q = _questionOf(a.questionId);
              return Container(
                width: double.infinity,
                padding: const EdgeInsets.fromLTRB(14, 8, 14, 12),
                decoration: const BoxDecoration(
                  border: Border(
                    top: BorderSide(color: AppColors.separator, width: 0.5),
                  ),
                ),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: <Widget>[
                    Row(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: <Widget>[
                        Expanded(
                          child: Text(
                            q.stem,
                            style: const TextStyle(
                              fontFamily: kFontFamily,
                              fontSize: 13,
                              height: 1.5,
                              color: AppColors.label,
                            ),
                          ),
                        ),
                        const SizedBox(width: 8),
                        _attributedBadge(a),
                      ],
                    ),
                    const SizedBox(height: 8),
                    _buildRegradeRow(a),
                    // 掌握度标记只对自己的题开放（公共题是别人上传的，
                    // 后端会 403，所以干脆不显示按钮）。
                    if (q.isMine) ...<Widget>[
                      const SizedBox(height: 6),
                      _buildMasteryRow(a),
                    ],
                  ],
                ),
              );
            }),
        ],
      ),
    );
  }

  /// 单题掌握度标记行：「已掌握 / 未掌握」两个按钮。
  Widget _buildMasteryRow(PracticeLocalAnswer a) {
    final bool? marked = _mastery[a.questionId];
    final bool busy = _marking.contains(a.questionId);
    if (busy) {
      return Row(
        children: <Widget>[
          const CupertinoActivityIndicator(radius: 7),
          const SizedBox(width: 8),
          const Text(
            '标记中…',
            style: TextStyle(
              fontFamily: kFontFamily,
              fontSize: 12,
              color: AppColors.secondaryLabel,
            ),
          ),
        ],
      );
    }
    if (marked == true) {
      return Row(
        children: <Widget>[
          const Icon(
            CupertinoIcons.checkmark_seal_fill,
            size: 16,
            color: AppColors.normal,
          ),
          const SizedBox(width: 6),
          const Text(
            '✓ 已掌握',
            style: TextStyle(
              fontFamily: kFontFamily,
              fontSize: 13,
              fontWeight: FontWeight.w600,
              color: AppColors.normal,
            ),
          ),
        ],
      );
    }
    if (marked == false) {
      return Row(
        children: <Widget>[
          const Icon(CupertinoIcons.clock, size: 16, color: AppColors.dueSoon),
          const SizedBox(width: 6),
          const Text(
            '待复习',
            style: TextStyle(
              fontFamily: kFontFamily,
              fontSize: 13,
              fontWeight: FontWeight.w600,
              color: AppColors.dueSoon,
            ),
          ),
        ],
      );
    }
    return Row(
      children: <Widget>[
        _masteryButton(
          label: '已掌握',
          color: AppColors.normal,
          onPressed: () => _markMastered(a),
        ),
        const SizedBox(width: 8),
        _masteryButton(
          label: '未掌握',
          color: AppColors.dueSoon,
          onPressed: () => _markUnmastered(a),
        ),
      ],
    );
  }

  Widget _masteryButton({
    required String label,
    required Color color,
    required VoidCallback onPressed,
  }) {
    return CupertinoButton(
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
      color: color.withValues(alpha: 0.12),
      borderRadius: BorderRadius.circular(AppRadii.chip),
      onPressed: onPressed,
      child: Text(
        label,
        style: TextStyle(
          fontFamily: kFontFamily,
          fontSize: 13,
          fontWeight: FontWeight.w600,
          color: color,
        ),
      ),
    );
  }

  /// 「全部标记已掌握」批量按钮。
  Widget _buildBatchMasteryButton() {
    return SizedBox(
      width: double.infinity,
      child: CupertinoButton(
        padding: const EdgeInsets.symmetric(vertical: 11),
        color: AppColors.normal.withValues(alpha: 0.12),
        borderRadius: BorderRadius.circular(AppRadii.chip + 4),
        onPressed: _markAllMastered,
        child: const Text(
          '全部标记已掌握',
          style: TextStyle(
            fontFamily: kFontFamily,
            fontSize: 15,
            fontWeight: FontWeight.w600,
            color: AppColors.normal,
          ),
        ),
      ),
    );
  }

  Widget _buildBottomButtons() {
    return Row(
      children: <Widget>[
        Expanded(
          child: CupertinoButton(
            padding: const EdgeInsets.symmetric(vertical: 13),
            color: AppColors.accent,
            borderRadius: BorderRadius.circular(AppRadii.chip + 4),
            onPressed: _retry,
            child: const Text(
              '再练一次',
              style: TextStyle(
                fontFamily: kFontFamily,
                fontSize: 16,
                fontWeight: FontWeight.w600,
                color: CupertinoColors.white,
              ),
            ),
          ),
        ),
        const SizedBox(width: 10),
        Expanded(
          child: CupertinoButton(
            padding: const EdgeInsets.symmetric(vertical: 13),
            color: AppColors.card,
            borderRadius: BorderRadius.circular(AppRadii.chip + 4),
            onPressed: () =>
                Navigator.of(context)
                    .popUntil((Route<void> route) => route.isFirst),
            child: const Text(
              '返回首页',
              style: TextStyle(
                fontFamily: kFontFamily,
                fontSize: 16,
                color: AppColors.accent,
              ),
            ),
          ),
        ),
      ],
    );
  }
}
