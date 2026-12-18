// 练习历史（练习 R1 · 任务 D1/D2）。
//
// 职责：列出自己的练习会话，点进去看每题对错，底部可「重做这次练习」。
//
// 归属：所有练习会话都写在本机 SQLite，按 user_id 隔离;
// 阶段2b-2 起列表与详情都从本地库读，不再调云端 practice 接口。
import 'package:flutter/cupertino.dart';

import '../api/practice_api.dart'
    show
        PracticeAnswerRecord,
        PracticeSessionDetail,
        PracticeSessionSummary,
        PracticeSource;
import '../config/api_config.dart' show kDemoUserId;
import '../local/grading_engine.dart'
    show
        BlankGrade,
        GradeMeta,
        GradeResult,
        PointGrade,
        applyManualHits,
        parseGradeMeta,
        restoreVerdict;
import '../local/local.dart'
    show
        AttemptsDao,
        DefectTicketsDao,
        kLocalDataRevision,
        loadDefectTicketById,
        LocalDb;
import '../local/local_practice.dart'
    show loadLocalPracticeSessionDetail, loadLocalPracticeSessions;
import '../theme/app_theme.dart';
import 'practice_config_page.dart';

import 'defect_detail_page.dart';
class PracticeHistoryPage extends StatefulWidget {
  const PracticeHistoryPage({super.key});

  @override
  State<PracticeHistoryPage> createState() => _PracticeHistoryPageState();
}

class _PracticeHistoryPageState extends State<PracticeHistoryPage> {
  List<PracticeSessionSummary> _sessions = const <PracticeSessionSummary>[];
  bool _loading = true;
  String? _error;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    setState(() {
      _loading = true;
      _error = null;
    });
    try {
      final List<PracticeSessionSummary> list = await loadLocalPracticeSessions(
        kDemoUserId,
      );
      if (!mounted) return;
      setState(() {
        _sessions = list;
        _loading = false;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _loading = false;
        _error = '练习记录读取失败：$e';
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    return CupertinoPageScaffold(
      backgroundColor: AppColors.groupedBackground,
      navigationBar: CupertinoNavigationBar(
        middle: const Text(
          '练习记录',
          style: TextStyle(fontFamily: kFontFamily, fontSize: 17),
        ),
        border: null,
        trailing: CupertinoButton(
          padding: EdgeInsets.zero,
          minimumSize: Size.zero,
          onPressed: _loading ? null : _load,
          child: const Icon(CupertinoIcons.refresh, size: 20),
        ),
      ),
      child: SafeArea(
        bottom: false,
        child: _loading
            ? const Center(child: CupertinoActivityIndicator())
            : _error != null
            ? _buildError()
            : _sessions.isEmpty
            ? _buildEmpty()
            : ListView.separated(
                physics: const BouncingScrollPhysics(
                  parent: AlwaysScrollableScrollPhysics(),
                ),
                padding: const EdgeInsets.fromLTRB(
                  AppSpacing.page,
                  16,
                  AppSpacing.page,
                  32,
                ),
                itemCount: _sessions.length,
                separatorBuilder: (_, __) => const SizedBox(height: 10),
                itemBuilder: (BuildContext context, int index) =>
                    _buildCard(_sessions[index]),
              ),
      ),
    );
  }

  Widget _buildError() {
    return Center(
      child: Padding(
        padding: const EdgeInsets.all(24),
        child: Column(
          mainAxisAlignment: MainAxisAlignment.center,
          children: <Widget>[
            const Icon(
              CupertinoIcons.wifi_exclamationmark,
              size: 40,
              color: AppColors.tertiaryLabel,
            ),
            const SizedBox(height: 12),
            Text(
              _error!,
              textAlign: TextAlign.center,
              style: const TextStyle(
                fontFamily: kFontFamily,
                fontSize: 14,
                height: 1.5,
                color: AppColors.secondaryLabel,
              ),
            ),
            const SizedBox(height: 16),
            CupertinoButton(
              color: AppColors.accent,
              borderRadius: BorderRadius.circular(AppRadii.chip + 4),
              padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 11),
              onPressed: _load,
              child: const Text(
                '重试',
                style: TextStyle(
                  fontFamily: kFontFamily,
                  fontSize: 15,
                  color: CupertinoColors.white,
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildEmpty() {
    return Center(
      child: Padding(
        padding: const EdgeInsets.all(24),
        child: Column(
          mainAxisAlignment: MainAxisAlignment.center,
          children: <Widget>[
            const Icon(
              CupertinoIcons.pencil_outline,
              size: 40,
              color: AppColors.tertiaryLabel,
            ),
            const SizedBox(height: 12),
            const Text(
              '还没有练习记录',
              style: TextStyle(
                fontFamily: kFontFamily,
                fontSize: 16,
                fontWeight: FontWeight.w600,
                color: AppColors.label,
              ),
            ),
            const SizedBox(height: 6),
            const Text(
              '做一组练习，提交后这里会留下记录。',
              textAlign: TextAlign.center,
              style: TextStyle(
                fontFamily: kFontFamily,
                fontSize: 13,
                height: 1.5,
                color: AppColors.secondaryLabel,
              ),
            ),
            const SizedBox(height: 16),
            CupertinoButton(
              color: AppColors.accent,
              borderRadius: BorderRadius.circular(AppRadii.chip + 4),
              padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 11),
              onPressed: () => Navigator.of(
                context,
              ).push<void>(appRoute<void>(context, const PracticeConfigPage())),
              child: const Text(
                '开始练习',
                style: TextStyle(
                  fontFamily: kFontFamily,
                  fontSize: 15,
                  color: CupertinoColors.white,
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildCard(PracticeSessionSummary s) {
    final String when = s.createdAt == null
        ? '时间未知'
        : '${s.createdAt!.year}-${_two(s.createdAt!.month)}-${_two(s.createdAt!.day)} '
              '${_two(s.createdAt!.hour)}:${_two(s.createdAt!.minute)}';
    return GestureDetector(
      behavior: HitTestBehavior.opaque,
      onTap: () => Navigator.of(context).push<void>(
        appRoute<void>(context, PracticeSessionDetailPage(sessionId: s.id)),
      ),
      child: Container(
        padding: const EdgeInsets.all(14),
        decoration: BoxDecoration(
          color: AppColors.card,
          borderRadius: BorderRadius.circular(AppRadii.card),
        ),
        child: Row(
          children: <Widget>[
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: <Widget>[
                  Text(
                    '$when · ${s.total} 道题',
                    style: const TextStyle(
                      fontFamily: kFontFamily,
                      fontSize: 14,
                      fontWeight: FontWeight.w600,
                      color: AppColors.label,
                    ),
                  ),
                  const SizedBox(height: 4),
                  Text(
                    '答对 ${s.correct} · 答错 ${s.wrong} · 正确率 ${s.accuracy.toStringAsFixed(1)}%',
                    style: const TextStyle(
                      fontFamily: kFontFamily,
                      fontSize: 13,
                      color: AppColors.secondaryLabel,
                    ),
                  ),
                ],
              ),
            ),
            const Icon(
              CupertinoIcons.chevron_forward,
              size: 16,
              color: AppColors.tertiaryLabel,
            ),
          ],
        ),
      ),
    );
  }

  static String _two(int v) => v.toString().padLeft(2, '0');
}

/// 单次练习详情（任务 D1 的「点击进详情」）。
///
/// 与「练习结果页」的区别：结果页是刚提交完的即时反馈（本地数据），
/// 这里是点历史卡片后从本机 SQLite 读出的完整记录（含逐题作答）。
class PracticeSessionDetailPage extends StatefulWidget {
  const PracticeSessionDetailPage({super.key, required this.sessionId});

  final String sessionId;

  @override
  State<PracticeSessionDetailPage> createState() =>
      _PracticeSessionDetailPageState();
}

class _PracticeSessionDetailPageState extends State<PracticeSessionDetailPage> {
  PracticeSessionDetail? _detail;
  bool _loading = true;
  String? _error;

  static const AttemptsDao _attemptsDao = AttemptsDao();

  /// 正在改判中的题（防重复点）。
  final Set<String> _regrading = <String>{};


  /// 阶段6-B B3：已归因徽标缓存 question wire id → 最近缺陷单 id。
  /// 键存在但值为 null 表示查过且没有单；键不存在表示还没查。
  final Map<String, String?> _attributedTicket = <String, String?>{};

  static const DefectTicketsDao _defectTicketsDao = DefectTicketsDao();
  @override
  void initState() {
    super.initState();
    _load();
    kLocalDataRevision.addListener(_onRevision);
  }

  @override
  void dispose() {
    kLocalDataRevision.removeListener(_onRevision);
    super.dispose();
  }

  /// 阶段6-B B3：预取每题最近缺陷单 id；徽标失败不挡页。
  Future<void> _prefetchAttributedTickets() async {
    final PracticeSessionDetail? d = _detail;
    if (d == null) return;
    try {
      final db = await LocalDb.instance.database;
      for (final PracticeAnswerRecord a in d.answers) {
        final String? id = await _defectTicketsDao.latestTicketIdByQuestion(
          db,
          kDemoUserId,
          a.questionId,
        );
        _attributedTicket[a.questionId] = id;
      }
      if (mounted) setState(() {});
    } catch (_) {
      // 徽标查询失败不影响历史详情主体。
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

  /// 阶段6-B B3：题面行右侧的「已归因」徽标；无单时返回空占位。
  Widget _attributedBadge(PracticeAnswerRecord a) {
    if (!_attributedTicket.containsKey(a.questionId)) {
      return const SizedBox.shrink();
    }
    final String? ticketId = _attributedTicket[a.questionId];
    if (ticketId == null) return const SizedBox.shrink();
    return GestureDetector(
      onTap: () => _openAttributedTicket(ticketId),
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 2),
        decoration: BoxDecoration(
          color: AppColors.accent.withValues(alpha: 0.12),
          borderRadius: BorderRadius.circular(AppRadii.chip),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: <Widget>[
            const Icon(
              CupertinoIcons.checkmark_seal_fill,
              size: 11,
              color: AppColors.accent,
            ),
            const SizedBox(width: 3),
            const Text(
              '已归因',
              style: TextStyle(
                fontFamily: kFontFamily,
                fontSize: 10,
                fontWeight: FontWeight.w600,
                color: AppColors.accent,
              ),
            ),
          ],
        ),
      ),
    );
  }

  Future<void> _load() async {
    setState(() {
      _loading = true;
      _error = null;
    });
    try {
      final PracticeSessionDetail? d = await loadLocalPracticeSessionDetail(
        widget.sessionId,
        kDemoUserId,
      );
      if (!mounted) return;
      if (d == null) {
        setState(() {
          _loading = false;
          _error = '这条练习记录不存在，或不属于当前用户。';
        });
        return;
      }
      setState(() {
        _detail = d;
        _loading = false;
      });
      _prefetchAttributedTickets();
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _loading = false;
        _error = '练习详情读取失败：$e';
      });
    }
  }

  Future<void> _redo() async {
    // 「重做这次练习」：用同样的范围（科目/来源）重新抽题。
    final PracticeSessionDetail? d = _detail;
    await Navigator.of(context).push<void>(
      appRoute<void>(
        context,
        PracticeConfigPage(
          initialSubjectId: d?.session.subjectId,
          initialKnowledgeNodeId: d?.session.knowledgeNodeId,
          initialSource: PracticeSource.fromWire(d?.session.source),
        ),
      ),
    );
  }

  /// 人工改判：与结果页同款流程 —— 反查 attempt.local_id，写回
  /// is_correct 与 grade_meta 快照，再替换 _detail 里的作答副本。
  /// 历史展示永远只读快照（见 _buildAnswer 的 restoreVerdict），
  /// 只有用户主动点按钮才会触发这里。
  Future<void> _regrade(PracticeAnswerRecord a, bool newCorrect) async {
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

      // 历史记录没有 grade_meta（老记录 / 公共题空答案）时造一条最小快照，
      // 让 applyManualHits 有可改的逐空（或逐要点）粒度。
      final GradeMeta baseMeta =
          parseGradeMeta(a.gradeMeta) ??
          GradeMeta(
            gradedBy: 'auto',
            blanks: a.type == 'short_answer'
                ? const <BlankGrade>[]
                : <BlankGrade>[
                    BlankGrade(
                      hit: a.isCorrect == true,
                      expected: '',
                      actual: a.userAnswer ?? '',
                    ),
                  ],
            points: a.type == 'short_answer'
                ? <PointGrade>[PointGrade(key: '', hit: a.isCorrect == true)]
                : const <PointGrade>[],
          );
      final GradeResult base = GradeResult(
        isCorrect: a.isCorrect,
        meta: baseMeta,
      );
      final GradeResult graded = applyManualHits(
        base: base,
        type: a.type,
        blankHits: List<bool>.filled(baseMeta.blanks.length, newCorrect),
        pointHits: List<bool>.filled(baseMeta.points.length, newCorrect),
      );
      // 退化规格（无 rubric / 无要点）下引擎算不出用户指定判定，
      // 以显式点击为准，快照仍保留 graded_by=manual 与命中标志。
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
        final PracticeSessionDetail d = _detail!;
        final List<PracticeAnswerRecord> next = List<PracticeAnswerRecord>.from(
          d.answers,
        );
        final int i = next.indexWhere(
          (PracticeAnswerRecord x) =>
              x.questionId == a.questionId && x.userAnswer == a.userAnswer,
        );
        if (i >= 0) {
          next[i] = PracticeAnswerRecord(
            questionId: a.questionId,
            stem: a.stem,
            type: a.type,
            userAnswer: a.userAnswer,
            correctAnswer: a.correctAnswer,
            analysis: a.analysis,
            isCorrect: finalResult.isCorrect,
            durationMs: a.durationMs,
            options: a.options,
            isMine: a.isMine,
            gradeMeta: finalResult.meta.toJson(),
          );
        }
        _detail = PracticeSessionDetail(session: d.session, answers: next);
      });
    } catch (e) {
      if (!mounted) return;
      _showMessage('改判失败', '$e');
    } finally {
      if (mounted) setState(() => _regrading.remove(key));
    }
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

  /// 单题「判对 / 判错」行。
  Widget _buildRegradeRow(PracticeAnswerRecord a) {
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
        _regradeButton(
          label: '判对',
          color: AppColors.normal,
          onPressed: () => _regrade(a, true),
        ),
        const SizedBox(width: 8),
        _regradeButton(
          label: '判错',
          color: AppColors.overdue,
          onPressed: () => _regrade(a, false),
        ),
      ],
    );
  }

  Widget _regradeButton({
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

  @override
  Widget build(BuildContext context) {
    return CupertinoPageScaffold(
      backgroundColor: AppColors.groupedBackground,
      navigationBar: const CupertinoNavigationBar(
        middle: Text(
          '练习详情',
          style: TextStyle(fontFamily: kFontFamily, fontSize: 17),
        ),
        border: null,
      ),
      child: SafeArea(
        bottom: false,
        child: _loading
            ? const Center(child: CupertinoActivityIndicator())
            : _error != null
            ? Center(
                child: Padding(
                  padding: const EdgeInsets.all(24),
                  child: Text(
                    _error!,
                    textAlign: TextAlign.center,
                    style: const TextStyle(
                      fontFamily: kFontFamily,
                      fontSize: 14,
                      height: 1.5,
                      color: AppColors.secondaryLabel,
                    ),
                  ),
                ),
              )
            : _buildBody(),
      ),
    );
  }

  Widget _buildBody() {
    final PracticeSessionDetail d = _detail!;
    final PracticeSessionSummary s = d.session;
    return ListView(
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
        Container(
          padding: const EdgeInsets.all(16),
          decoration: BoxDecoration(
            color: AppColors.card,
            borderRadius: BorderRadius.circular(AppRadii.card),
          ),
          child: Row(
            children: <Widget>[
              _cell('答对', '${s.correct}', AppColors.normal),
              _cell('答错', '${s.wrong}', AppColors.overdue),
              _cell('总题数', '${s.total}', AppColors.label),
              _cell(
                '正确率',
                '${s.accuracy.toStringAsFixed(1)}%',
                AppColors.accent,
              ),
            ],
          ),
        ),
        const SizedBox(height: 16),
        if (d.answers.isEmpty)
          const Text(
            '这次练习没有留下作答明细。',
            style: TextStyle(
              fontFamily: kFontFamily,
              fontSize: 13,
              color: AppColors.secondaryLabel,
            ),
          ),
        ...d.answers.map(_buildAnswer),
        const SizedBox(height: 24),
        CupertinoButton(
          color: AppColors.accent,
          borderRadius: BorderRadius.circular(AppRadii.chip + 4),
          padding: const EdgeInsets.symmetric(vertical: 13),
          onPressed: _redo,
          child: const Text(
            '重做这次练习',
            style: TextStyle(
              fontFamily: kFontFamily,
              fontSize: 16,
              fontWeight: FontWeight.w600,
              color: CupertinoColors.white,
            ),
          ),
        ),
      ],
    );
  }

  Widget _cell(String label, String value, Color color) {
    return Expanded(
      child: Column(
        children: <Widget>[
          Text(
            value,
            style: TextStyle(
              fontFamily: kFontFamily,
              fontSize: 20,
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

  Widget _buildAnswer(PracticeAnswerRecord a) {
    final Color color = a.isCorrect == true
        ? AppColors.normal
        : a.isCorrect == false
        ? AppColors.overdue
        : AppColors.secondaryLabel;
    final String badge = a.isCorrect == true
        ? '答对'
        : a.isCorrect == false
        ? '答错'
        : '未判定';
    return Padding(
      padding: const EdgeInsets.only(bottom: 10),
      child: Container(
        padding: const EdgeInsets.all(14),
        decoration: BoxDecoration(
          color: AppColors.card,
          borderRadius: BorderRadius.circular(AppRadii.card),
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: <Widget>[
            Row(
              children: <Widget>[
                Expanded(
                  child: Text(
                    a.stem,
                    style: const TextStyle(
                      fontFamily: kFontFamily,
                      fontSize: 14,
                      height: 1.5,
                      color: AppColors.label,
                    ),
                  ),
                ),
                const SizedBox(width: 8),
                Text(
                  badge,
                  style: TextStyle(
                    fontFamily: kFontFamily,
                    fontSize: 12,
                    fontWeight: FontWeight.w600,
                    color: color,
                  ),
                ),
                const SizedBox(width: 6),
                _attributedBadge(a),
              ],
            ),
            const SizedBox(height: 8),
            Text(
              '你的答案：${(a.userAnswer == null || a.userAnswer!.isEmpty) ? '未作答' : a.userAnswer}',
              style: const TextStyle(
                fontFamily: kFontFamily,
                fontSize: 12,
                color: AppColors.secondaryLabel,
              ),
            ),
            if (a.correctAnswer != null && a.correctAnswer!.isNotEmpty)
              Text(
                '正确答案：${a.correctAnswer}',
                style: const TextStyle(
                  fontFamily: kFontFamily,
                  fontSize: 12,
                  color: AppColors.secondaryLabel,
                ),
              ),
            const SizedBox(height: 6),
            Text(
              '判定快照：${restoreVerdict(a.gradeMeta).display}',
              style: const TextStyle(
                fontFamily: kFontFamily,
                fontSize: 12,
                color: AppColors.secondaryLabel,
              ),
            ),
            const SizedBox(height: 10),
            _buildRegradeRow(a),
          ],
        ),
      ),
    );
  }
}
