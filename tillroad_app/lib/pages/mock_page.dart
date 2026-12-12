// 「我的模考」列表页。
//
// ── 数据只从本机 SQLite 来 ────────────────────────────────────────────────
// 模考从组卷、作答到报告落盘全在本地完成，列表自然也只读本地：
// `listLocalMockExamsAsApi` 顶掉了原来 `GET /exam-profiles/:id/mock-exams`
// 的两路分页请求。不拉云端还有个现实原因：本地卷没有 server_id
// （见 `local_schema.dart` 的 v4 注释），云端那份列表根本看不到本机的卷，
// 两边各读一次只会让用户觉得「刚考完的卷不在列表里」。
//
// ── 为什么仍然先读 exam_profile ───────────────────────────────────────────
// 用户可能有多个考试目标（省考 / 国考），而模考天然属于「某次备考」。
// 先读本地 `exam_profiles`，用排在最前的 active 那张当当前目标 —— 与首页
// 倒计时用的是同一个目标，避免「首页显示省考 46 天、模考列表却在看国考」。
// 本地卷的 `exam_profile_id` 也来自这张表，id 同源才过滤得出正确的卷。
//
// ── 已交卷 / 未交卷为什么分开显示 ─────────────────────────────────────────
// 一次查询取回该目标下的全部卷，再按 `isSubmitted` 分两段：未交卷的是
// 「开了没交」的残留，混在历史列表里会让「平均正确率」这类直觉判断失真，
// 所以两张表分开 —— 顶部「进行中」放未交卷，下面才是历史。
//
// 注意：本轮仍然没有续答。`listLocalMockExamsAsApi` 只给卷元数据
// （题量/模式/时间），读不到题干与选项，点进去只能是一个空答题页；
// 宁可点未交卷那条时坦白说明，也不给一个点了没反应的恢复入口。
// 作答本身已由答题页暂存在本机（`saveLocalMockAnswer`），不会丢。
import 'package:flutter/cupertino.dart';

import '../api/mock_api.dart';
import '../config/api_config.dart';
import '../local/local.dart';
import '../theme/app_theme.dart';
import '../widgets/common.dart';
import '../widgets/defect_badges.dart';
import 'mock_create_page.dart';
import 'mock_report_page.dart';

class MockPage extends StatefulWidget {
  const MockPage({super.key});

  @override
  State<MockPage> createState() => _MockPageState();
}

class _MockPageState extends State<MockPage> {
  List<MockExam>? _submitted;
  String _profileLabel = '';
  List<MockExam> _pending = const <MockExam>[];
  // 错误存文案而不是 `ApiException`：本地失败可能是「库打不开」「缺报告」
  // 或 sqflite 的原始错误，来源不止一种，页面只负责把能读的那句贴出来。
  String? _error;
  bool _loading = true;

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
      // 1) 先确定当前考试目标（本地表里 active 优先，见 `loadExamProfiles`）
      final List<Map<String, Object?>> profiles =
          await loadExamProfiles(kDemoUserId);
      if (!mounted) return;
      if (profiles.isEmpty) {
        // 没有考试目标就没有组卷归属，本地也不可能有这个目标下的卷。
        setState(() {
          _loading = false;
          _submitted = const <MockExam>[];
          _pending = const <MockExam>[];
        });
        return;
      }
      final Map<String, Object?> profile = profiles.first;
      final String profileId = '${profile['id']}';
      final String label = '${profile['target_label'] ?? '考试目标'}';

      // 2) 一次取回该目标下的全部本地卷，再按是否交卷分两段。
      // 云端要发两路请求（`submitted=true` / 全部）是因为服务端分页；
      // 本地一次查询就能拿全，没必要为了对齐旧代码多读一遍库。
      final List<MockExam> all =
          await listLocalMockExamsAsApi(examProfileId: profileId);
      if (!mounted) return;
      setState(() {
        _profileLabel = label;
        _submitted =
            all.where((MockExam e) => e.isSubmitted).toList(growable: false);
        _pending =
            all.where((MockExam e) => !e.isSubmitted).toList(growable: false);
        _loading = false;
      });
    } on LocalDbUnavailableException {
      if (!mounted) return;
      setState(() {
        _loading = false;
        _error = _localUnavailableMessage;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _loading = false;
        // 库不可用时 `loadExamProfiles` 抛的可能是 sqflite 的原始错误
        // （它不检查 `kLocalDbReady`），所以按开关分流：不可用给统一提示，
        // 可用才把原始错误摊给用户。
        _error = kLocalDbReady ? '加载模考记录失败：$e' : _localUnavailableMessage;
      });
    }
  }

  /// 本地库不可用时的统一提示（与组卷页、答题页同一口径）。
  ///
  /// 列表、组卷、交卷、报告四处的数据都在本机 SQLite 里，
  /// 库打不开就没有第二条路 —— 也**不回退云端列表**：云端没有本地卷
  /// （本地卷没有 server_id），退回去只会显示一份空的记录，看着像「考的全丢了」。
  String get _localUnavailableMessage {
    final String? reason = kLocalDbUnavailableReason;
    return '本地题库不可用，暂时读不到模考记录。请重启 App 再试；'
        '如果一直失败，请把下面的原因告诉开发者：\n'
        '${reason ?? '本地数据库初始化失败'}';
  }

  Future<void> _openCreate() async {
    final bool? created =
        await Navigator.of(context).push<bool>(appRoute<bool>(context, const MockCreatePage()));
    // 组卷成功后配置页用 replace 进答题页，答题页再 replace 进报告页，
    // 所以这里只在「用户从配置页直接返回」时收到 null；无论如何都刷新一次。
    if (!mounted) return;
    if (created == true || created == null) await _load();
  }

  /// 打开一张本地卷的报告。
  ///
  /// 报告在交卷那次事务里就写进 `mock_reports` 了，这里只是读库：
  /// 没有「再请求一次 /report」的往返，也就不会有「卷交了但报告拉不到」。
  /// 注意 `exam.id` 对本地卷就是 `LocalMockExam.localId`（见 `toMockExam`）。
  Future<void> _openReport(MockExam exam) async {
    if (!exam.isSubmitted) {
      _toast('该卷还没有交卷。本轮不支持续答（列表读不到题干与选项），'
          '已作答的内容留在本机，但要继续只能重新组卷作答。');
      return;
    }
    try {
      final MockReport report = await loadLocalMockReport(exam.id);
      if (!mounted) return;
      await Navigator.of(context).push<void>(
        appRoute<void>(
          context,
          MockReportPage(
            examId: exam.id,
            report: report,
            questions: const <MockQuestion>[],
            timedOut: false,
            elapsedMs: 0,
          ),
        ),
      );
    } on LocalMockExamException catch (e) {
      if (!mounted) return;
      _toast('读取报告失败：${e.message}');
    } on LocalDbUnavailableException {
      if (!mounted) return;
      _toast(_localUnavailableMessage);
    } catch (e) {
      if (!mounted) return;
      _toast(kLocalDbReady ? '读取报告失败：$e' : _localUnavailableMessage);
    }
  }

  void _toast(String message) {
    showCupertinoDialog<void>(
      context: context,
      builder: (BuildContext ctx) => CupertinoAlertDialog(
        content: Padding(
          padding: const EdgeInsets.only(top: 8),
          child: Text(
            message,
            style: const TextStyle(
              fontFamily: kFontFamily,
              fontSize: 14,
              height: 1.45,
            ),
          ),
        ),
        actions: <Widget>[
          CupertinoDialogAction(
            onPressed: () => Navigator.of(ctx).pop(),
            child: const Text(
              '好',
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

  @override
  Widget build(BuildContext context) {
    return CupertinoPageScaffold(
      backgroundColor: AppColors.groupedBackground,
      child: CustomScrollView(
        physics: const BouncingScrollPhysics(
          parent: AlwaysScrollableScrollPhysics(),
        ),
        slivers: <Widget>[
          CupertinoSliverNavigationBar(
            largeTitle: const Text('模考'),
            trailing: CupertinoButton(
              padding: EdgeInsets.zero,
              minimumSize: Size.zero,
              onPressed: _loading ? null : _openCreate,
              child: const Text(
                '开始模考',
                style: TextStyle(
                  fontFamily: kFontFamily,
                  fontSize: 16,
                  fontWeight: FontWeight.w600,
                  color: AppColors.accent,
                ),
              ),
            ),
            border: const Border(
              bottom: BorderSide(color: AppColors.separator, width: 0.5),
            ),
          ),
          // 下拉刷新：_load 会重置 _loading，滚动区保持在原位
          CupertinoSliverRefreshControl(onRefresh: _load),
          ..._buildSlivers(),
        ],
      ),
    );
  }

  List<Widget> _buildSlivers() {
    if (_loading) {
      return const <Widget>[
        SliverFillRemaining(
          hasScrollBody: false,
          child: Center(
            child: CupertinoActivityIndicator(radius: 12),
          ),
        ),
      ];
    }
    if (_error != null) {
      return <Widget>[
        SliverFillRemaining(
          hasScrollBody: false,
          child: _ErrorView(message: _error!, onRetry: _load),
        ),
      ];
    }
    final List<MockExam> submitted = _submitted ?? const <MockExam>[];
    if (submitted.isEmpty && _pending.isEmpty) {
      return <Widget>[
        SliverFillRemaining(
          hasScrollBody: false,
          child: EmptyState(
            icon: CupertinoIcons.timer,
            title: '还没有模考记录',
            message: '点右上角「开始模考」，选好范围与限时就能开一卷',
            actionLabel: '开始模考',
            onAction: _openCreate,
          ),
        ),
      ];
    }
    return <Widget>[
      SliverToBoxAdapter(
        child: Padding(
          padding: const EdgeInsets.fromLTRB(
            AppSpacing.page,
            8,
            AppSpacing.page,
            0,
          ),
          child: SectionHeader(
            text: _profileLabel.isEmpty ? '模考记录' : _profileLabel,
            trailing: Text(
              '共 ${submitted.length} 次已交卷',
              style: const TextStyle(
                fontFamily: kFontFamily,
                fontSize: 12,
                color: AppColors.secondaryLabel,
              ),
            ),
          ),
        ),
      ),
      if (_pending.isNotEmpty)
        SliverToBoxAdapter(
          child: Padding(
            padding: const EdgeInsets.fromLTRB(
              AppSpacing.page,
              0,
              AppSpacing.page,
              AppSpacing.cardGap,
            ),
            child: CardShell(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: <Widget>[
                  const Text(
                    '进行中',
                    style: TextStyle(
                      fontFamily: kFontFamily,
                      fontSize: 15,
                      fontWeight: FontWeight.w600,
                      color: AppColors.label,
                    ),
                  ),
                  const SizedBox(height: 4),
                  const Text(
                    '这些卷子开了但没交卷。作答已暂存在本机，但本轮还不支持续答，'
                    '点开只能看到一个空答题页，想继续请重新组卷作答。',
                    style: TextStyle(
                      fontFamily: kFontFamily,
                      fontSize: 11,
                      height: 1.45,
                      color: AppColors.secondaryLabel,
                    ),
                  ),
                  const SizedBox(height: 8),
                  ..._pending.map((MockExam e) => Padding(
                        padding: const EdgeInsets.only(top: 6),
                        child: GestureDetector(
                          behavior: HitTestBehavior.opaque,
                          onTap: () => _openReport(e),
                          child: Row(
                            children: <Widget>[
                              Expanded(
                                child: Text(
                                  '${e.modeLabel} · ${e.plannedCount} 题 · '
                                  '${_formatDate(e.createdAt)}',
                                  style: const TextStyle(
                                    fontFamily: kFontFamily,
                                    fontSize: 13,
                                    color: AppColors.label,
                                  ),
                                ),
                              ),
                              const Text(
                                '未交卷',
                                style: TextStyle(
                                  fontFamily: kFontFamily,
                                  fontSize: 11,
                                  fontWeight: FontWeight.w600,
                                  color: AppColors.dueSoon,
                                ),
                              ),
                            ],
                          ),
                        ),
                      )),
                ],
              ),
            ),
          ),
        ),
      SliverPadding(
        padding: const EdgeInsets.fromLTRB(
          AppSpacing.page,
          0,
          AppSpacing.page,
          24,
        ),
        sliver: SliverList.separated(
          itemCount: submitted.length,
          separatorBuilder: (BuildContext _, int _) =>
              const SizedBox(height: AppSpacing.cardGap),
          itemBuilder: (BuildContext context, int i) => _ExamCard(
            exam: submitted[i],
            onTap: () => _openReport(submitted[i]),
          ),
        ),
      ),
    ];
  }

  static String _formatDate(DateTime dt) {
    final String m = dt.month.toString().padLeft(2, '0');
    final String d = dt.day.toString().padLeft(2, '0');
    final String hh = dt.hour.toString().padLeft(2, '0');
    final String mm = dt.minute.toString().padLeft(2, '0');
    return '$m-$d $hh:$mm';
  }
}

/// 一条历史模考记录。
class _ExamCard extends StatelessWidget {
  const _ExamCard({required this.exam, required this.onTap});

  final MockExam exam;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    // 列表里 `report` 是完整的 report jsonb，所以能直接读出正确率，
    // 不需要再为每张卡单独请求 /report（那会变成 N+1 次往返）。
    final Map<String, Object?>? report = exam.report;
    final Map<String, Object?> overall = report?['overall'] is Map
        ? (report!['overall']! as Map).cast<String, Object?>()
        : const <String, Object?>{};
    final Object? accRaw = overall['accuracy'];
    final double? acc = accRaw is num ? accRaw.toDouble() : null;
    final int total = overall['total'] is num ? (overall['total']! as num).toInt() : 0;
    final int correct =
        overall['correct'] is num ? (overall['correct']! as num).toInt() : 0;
    final Color accColor = acc == null
        ? AppColors.tertiaryLabel
        : (acc < 0.5
            ? AppColors.overdue
            : (acc < 0.8 ? AppColors.dueSoon : AppColors.normal));

    return PressableCard(
      onTap: onTap,
      child: Container(
        padding: const EdgeInsets.all(AppSpacing.cardPadding),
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
                  Row(
                    children: <Widget>[
                      Text(
                        exam.modeLabel,
                        style: const TextStyle(
                          fontFamily: kFontFamily,
                          fontSize: 15,
                          fontWeight: FontWeight.w600,
                          color: AppColors.label,
                        ),
                      ),
                      const SizedBox(width: 6),
                      Text(
                        '${exam.plannedCount} 题',
                        style: const TextStyle(
                          fontFamily: kFontFamily,
                          fontSize: 12,
                          color: AppColors.secondaryLabel,
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 4),
                  Text(
                    '${_MockPageState._formatDate(exam.createdAt)}'
                    '${exam.durationLimitMs == null ? '' : ' · 限时 ${(exam.durationLimitMs! / 60000).round()} 分钟'}',
                    style: const TextStyle(
                      fontFamily: kFontFamily,
                      fontSize: 11,
                      color: AppColors.tertiaryLabel,
                    ),
                  ),
                ],
              ),
            ),
            const SizedBox(width: 12),
            Column(
              crossAxisAlignment: CrossAxisAlignment.end,
              children: <Widget>[
                Text(
                  acc == null ? '—' : '${(acc * 100).round()}%',
                  style: TextStyle(
                    fontFamily: kFontFamily,
                    fontSize: 20,
                    fontWeight: FontWeight.w700,
                    color: accColor,
                    fontFeatures: const <FontFeature>[
                      FontFeature.tabularFigures(),
                    ],
                  ),
                ),
                const SizedBox(height: 2),
                Text(
                  '答对 $correct/$total',
                  style: const TextStyle(
                    fontFamily: kFontFamily,
                    fontSize: 11,
                    color: AppColors.secondaryLabel,
                    fontFeatures: <FontFeature>[FontFeature.tabularFigures()],
                  ),
                ),
              ],
            ),
            const SizedBox(width: 4),
            const Icon(
              CupertinoIcons.chevron_right,
              size: 16,
              color: AppColors.tertiaryLabel,
            ),
          ],
        ),
      ),
    );
  }
}

class _ErrorView extends StatelessWidget {
  const _ErrorView({required this.message, required this.onRetry});

  final String message;
  final VoidCallback onRetry;

  @override
  Widget build(BuildContext context) {
    return Center(
      child: Padding(
        padding: const EdgeInsets.all(AppSpacing.page),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: <Widget>[
            const Icon(
              CupertinoIcons.exclamationmark_circle,
              size: 36,
              color: AppColors.secondaryLabel,
            ),
            const SizedBox(height: 12),
            Text(
              '加载失败：$message',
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
              padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 10),
              color: AppColors.card,
              borderRadius: BorderRadius.circular(AppRadii.chip + 4),
              onPressed: onRetry,
              child: const Text(
                '重试',
                style: TextStyle(
                  fontFamily: kFontFamily,
                  fontSize: 15,
                  fontWeight: FontWeight.w600,
                  color: AppColors.accent,
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}
