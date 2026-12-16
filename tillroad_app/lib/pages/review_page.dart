// 复盘列表页（FE-06 任务 C）——替换 FE-01 的空状态。
//
// ── 复盘数据全部来自本地 ─────────────────────────────────────────────────
// 指标由 local_review.dart 从本地表实时聚合，列表直接读 review_cycles 表，
// 不再请求云端 /review-cycles。切换「日 / 周 / 月」chip 只做本地过滤，
// 不等网络；一次读出全量才能区分「一条复盘都没有」与「该类型下没有记录」
// 两种空态。
//
// ── 生成流程 ─────────────────────────────────────────────────────────────
// 右上角「生成复盘」→ ActionSheet 选周期类型 → 本地计算 + 写 review_cycles。
//   · 成功：刷新列表 + 直接进详情（用户刚点「生成」，想看的必然是它）。
//   · 该周期已有：弹窗告知并提供「查看已有」——直接把那条本地记录打开。
import 'package:flutter/cupertino.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../api/review_api.dart';
import '../config/api_config.dart';
import '../config/local_config.dart' show kLocalDbReady;
import '../local/first_fill.dart' show kLocalDataRevision;
import '../local/local_db.dart' show LocalDb;
import '../local/local_review.dart'
    show
        buildLocalReviewCycle,
        currentLocalPeriod,
        loadLocalReviewCycles,
        saveLocalReviewCycle;
import '../theme/app_theme.dart';
import '../widgets/common.dart';
import '../widgets/defect_badges.dart';
import 'review_detail_page.dart';

class ReviewPage extends StatefulWidget {
  const ReviewPage({super.key});

  @override
  State<ReviewPage> createState() => _ReviewPageState();
}

class _ReviewPageState extends State<ReviewPage> {
  /// 首启种子标记：用户主动删光复盘后不应再被自动补回。
  static const String _kSeededKey = 'review_local_seeded_v1';

  /// 当前选中的周期类型。默认「周」——备考最常见的复盘粒度。
  ReviewCycleType _type = ReviewCycleType.weekly;

  /// null = 正在加载；非 null = 已拿到全量结果（可能是空列表）。
  List<ReviewCycle>? _all;
  String? _error;

  /// 生成本地复盘在飞时禁掉按钮，避免连点造出两份。
  bool _creating = false;

  @override
  void initState() {
    super.initState();
    _load();
  }

  /// [silent] 为 true 时不清空 `_all`：用于从详情页返回后的静默刷新，
  /// 避免整页闪一下骨架把用户的滚动位置重置掉。
  Future<void> _load({bool silent = false}) async {
    if (!silent) {
      setState(() {
        _all = null;
        _error = null;
      });
    }

    if (!kLocalDbReady) {
      if (!silent && mounted) {
        setState(() => _error = '本地数据库尚未就绪，暂无法读取复盘。');
      }
      return;
    }

    try {
      final db = await LocalDb.instance.database;
      List<ReviewCycle> cycles = await loadLocalReviewCycles(db, kDemoUserId);
      if (cycles.isEmpty) {
        // 仅首次进入时按本地口径生成日 / 周 / 月三条快照存库；
        // 用户主动删光后不再自动补回，保证删除结果可见。
        final SharedPreferences prefs = await SharedPreferences.getInstance();
        if (prefs.getBool(_kSeededKey) != true) {
          final DateTime now = DateTime.now();
          for (final ReviewCycleType type in ReviewCycleType.values) {
            final ReviewCycle cycle = await buildLocalReviewCycle(
              db,
              userId: kDemoUserId,
              type: type,
              now: now,
            );
            await saveLocalReviewCycle(db, cycle);
          }
          await prefs.setBool(_kSeededKey, true);
          kLocalDataRevision.value++;
          cycles = await loadLocalReviewCycles(db, kDemoUserId);
        }
      }
      if (!mounted) return;
      setState(() {
        _all = cycles;
        _error = null;
      });
    } catch (e) {
      if (!mounted || silent) return;
      setState(() => _error = '读取本地复盘失败：$e');
    }
  }

  List<ReviewCycle> get _visible {
    final List<ReviewCycle>? all = _all;
    if (all == null) return const <ReviewCycle>[];
    return all
        .where((ReviewCycle c) => c.cycleType == _type)
        .toList(growable: false);
  }

  Map<ReviewCycleType, int> get _counts {
    final List<ReviewCycle> all = _all ?? const <ReviewCycle>[];
    final Map<ReviewCycleType, int> out = <ReviewCycleType, int>{};
    for (final ReviewCycleType t in ReviewCycleType.values) {
      out[t] = all.where((ReviewCycle c) => c.cycleType == t).length;
    }
    return out;
  }

  // ─────────── 生成 ───────────

  Future<void> _generate() async {
    if (_creating) return;
    if (!kLocalDbReady) {
      _toast('本地数据库尚未就绪，请稍后再试。');
      return;
    }

    final ReviewCycleType? picked = await showCupertinoModalPopup<ReviewCycleType>(
      context: context,
      builder: (BuildContext ctx) => CupertinoActionSheet(
        title: const Text(
          '生成复盘',
          style: TextStyle(
            fontFamily: kFontFamily,
            fontSize: 15,
            fontWeight: FontWeight.w600,
            color: AppColors.label,
          ),
        ),
        message: const Text(
          '按当前时间算出周期后生成一份快照。\n快照不会随后续数据变化而更新。',
          style: TextStyle(
            fontFamily: kFontFamily,
            fontSize: 13,
            height: 1.4,
            color: AppColors.secondaryLabel,
          ),
        ),
        actions: <Widget>[
          for (final ReviewCycleType t in ReviewCycleType.values)
            CupertinoActionSheetAction(
              // 周期标签由本地 currentLocalPeriod 计算（Asia/Shanghai 日界）。
              onPressed: () => Navigator.of(ctx).pop(t),
              child: Text(
                '生成${t.label}',
                style: const TextStyle(
                  fontFamily: kFontFamily,
                  fontSize: 20,
                  fontWeight: FontWeight.w400,
                  color: AppColors.accent,
                ),
              ),
            ),
        ],
        cancelButton: CupertinoActionSheetAction(
          isDefaultAction: true,
          onPressed: () => Navigator.of(ctx).pop(),
          child: const Text(
            '取消',
            style: TextStyle(
              fontFamily: kFontFamily,
              fontSize: 20,
              fontWeight: FontWeight.w600,
              color: AppColors.accent,
            ),
          ),
        ),
      ),
    );
    if (picked == null || !mounted) return;

    setState(() => _creating = true);
    try {
      final db = await LocalDb.instance.database;
      final String period = currentLocalPeriod(picked);
      final List<ReviewCycle> existing =
          (await loadLocalReviewCycles(db, kDemoUserId, type: picked))
              .where((ReviewCycle c) => c.period == period)
              .toList(growable: false);

      if (existing.isNotEmpty) {
        if (!mounted) return;
        setState(() => _creating = false);
        await _handleAlreadyExists(existing.first, picked);
        return;
      }

      final ReviewCycle created = await buildLocalReviewCycle(
        db,
        userId: kDemoUserId,
        type: picked,
        now: DateTime.now(),
      );
      await saveLocalReviewCycle(db, created);
      kLocalDataRevision.value++;
      if (!mounted) return;
      setState(() {
        _creating = false;
        _type = picked;
      });
      await _load(silent: true);
      if (!mounted) return;
      await _openDetail(created);
    } catch (_) {
      if (!mounted) return;
      setState(() => _creating = false);
      _toast('生成复盘时出现未知错误。');
    }
  }

  Future<void> _handleAlreadyExists(ReviewCycle existing, ReviewCycleType type) async {
    final bool? go = await showCupertinoDialog<bool>(
      context: context,
      builder: (BuildContext ctx) => CupertinoAlertDialog(
        title: const Text(
          '该周期已有复盘',
          style: TextStyle(
            fontFamily: kFontFamily,
            fontSize: 17,
            fontWeight: FontWeight.w600,
          ),
        ),
        content: Padding(
          padding: const EdgeInsets.only(top: 6),
          child: Text(
            '${type.label}的当前周期已经生成过一份。\n'
            '如需重新生成：先打开已有那份删除，再生成新的。',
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
              '知道了',
              style: TextStyle(
                fontFamily: kFontFamily,
                fontSize: 17,
                color: AppColors.accent,
              ),
            ),
          ),
          CupertinoDialogAction(
            isDefaultAction: true,
            onPressed: () => Navigator.of(ctx).pop(true),
            child: const Text(
              '查看已有',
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
    if (go != true || !mounted) return;

    setState(() => _type = existing.cycleType);
    await _load(silent: true);
    if (!mounted) return;
    await _openDetail(existing);
  }

  Future<void> _openDetail(ReviewCycle cycle) async {
    await Navigator.of(context).push<bool>(
      appRoute<bool>(context, ReviewDetailPage(cycle: cycle)),
    );
    if (!mounted) return;
    // 详情页可能改了 completed 或删掉了这条，回来一律静默刷新。
    await _load(silent: true);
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
    final List<ReviewCycle> visible = _visible;
    final bool loading = _all == null && _error == null;
    final bool failed = _error != null;

    return CupertinoPageScaffold(
      backgroundColor: AppColors.groupedBackground,
      child: CustomScrollView(
        physics: const BouncingScrollPhysics(
          parent: AlwaysScrollableScrollPhysics(),
        ),
        slivers: <Widget>[
          CupertinoSliverNavigationBar(
            largeTitle: const Text('复盘'),
            trailing: CupertinoButton(
              padding: EdgeInsets.zero,
              minimumSize: Size.zero,
              onPressed: _creating ? null : _generate,
              child: Text(
                _creating ? '生成中…' : '生成复盘',
                style: TextStyle(
                  fontFamily: kFontFamily,
                  fontSize: 16,
                  fontWeight: FontWeight.w600,
                  color: _creating ? AppColors.tertiaryLabel : AppColors.accent,
                ),
              ),
            ),
            border: const Border(
              bottom: BorderSide(color: AppColors.separator, width: 0.5),
            ),
          ),

          // 下拉刷新（静默失败不打断）
          CupertinoSliverRefreshControl(
            onRefresh: () => _load(silent: true),
          ),

          // 周期类型切换条：加载/出错时不显示，避免 0 计数误导
          if (!loading && !failed)
            SliverToBoxAdapter(
              child: _TypeChipRow(
                selected: _type,
                counts: _counts,
                onChanged: (ReviewCycleType next) {
                  if (next == _type) return;
                  setState(() => _type = next);
                },
              ),
            ),

          if (loading)
            const SliverFillRemaining(
              hasScrollBody: false,
              child: Center(child: CupertinoActivityIndicator(radius: 14)),
            )
          else if (failed)
            SliverFillRemaining(
              hasScrollBody: false,
              child: _LoadErrorView(message: _error!, onRetry: _load),
            )
          else if ((_all ?? const <ReviewCycle>[]).isEmpty)
            // 空态一：这个人从来没生成过复盘
            SliverFillRemaining(
              hasScrollBody: false,
              child: EmptyState(
                icon: CupertinoIcons.chart_bar,
                title: '还没有复盘记录',
                message: '点右上角「生成复盘」，选日 / 周 / 月就能生成一份快照',
                actionLabel: '生成复盘',
                onAction: _generate,
              ),
            )
          else if (visible.isEmpty)
            // 空态二：有复盘，但当前类型下没有 —— 文案必须换，否则用户会以为
            // 数据丢了（这是两个完全不同的状态，任务 C6 要求区分）。
            SliverFillRemaining(
              hasScrollBody: false,
              child: EmptyState(
                icon: CupertinoIcons.chart_bar,
                title: '「${_type.label}」下暂无记录',
                message: '切到其它周期类型看看，或直接生成一份${_type.label}',
                actionLabel: '生成${_type.label}',
                onAction: _generate,
              ),
            )
          else
            SliverPadding(
              padding: const EdgeInsets.fromLTRB(
                AppSpacing.page,
                0,
                AppSpacing.page,
                24,
              ),
              sliver: SliverList.separated(
                itemCount: visible.length,
                separatorBuilder: (_, _) => const SizedBox(
                  height: AppSpacing.cardGap,
                ),
                itemBuilder: (BuildContext context, int index) {
                  final ReviewCycle cycle = visible[index];
                  return _CycleCard(
                    cycle: cycle,
                    onTap: () => _openDetail(cycle),
                  );
                },
              ),
            ),
        ],
      ),
    );
  }
}

/// 日 / 周 / 月三档切换（任务 C2 要求 AnimatedContainer 250ms 过渡）。
class _TypeChipRow extends StatelessWidget {
  const _TypeChipRow({
    required this.selected,
    required this.counts,
    required this.onChanged,
  });

  final ReviewCycleType selected;
  final Map<ReviewCycleType, int> counts;
  final ValueChanged<ReviewCycleType> onChanged;

  @override
  Widget build(BuildContext context) {
    final bool reduce = MediaQuery.maybeOf(context)?.disableAnimations ?? false;
    final List<ReviewCycleType> all = ReviewCycleType.values;

    return Padding(
      padding: const EdgeInsets.fromLTRB(
        AppSpacing.page,
        8,
        AppSpacing.page,
        12,
      ),
      child: Row(
        children: <Widget>[
          for (int i = 0; i < all.length; i++)
            Expanded(
              child: Padding(
                padding: EdgeInsets.only(right: i == all.length - 1 ? 0 : 8),
                child: GestureDetector(
                  behavior: HitTestBehavior.opaque,
                  onTap: () {
                    if (all[i] != selected) onChanged(all[i]);
                  },
                  child: AnimatedContainer(
                    // Reduce Motion 下直接切色，不做 250ms 插值
                    duration: reduce
                        ? Duration.zero
                        : AppDurations.countdown,
                    curve: Curves.easeInOut,
                    height: 36,
                    alignment: Alignment.center,
                    decoration: BoxDecoration(
                      color: all[i] == selected
                          ? AppColors.accent.withValues(alpha: 0.12)
                          : AppColors.card,
                      borderRadius: BorderRadius.circular(AppRadii.chip),
                      border: Border.all(
                        color: all[i] == selected
                            ? AppColors.accent.withValues(alpha: 0.55)
                            : AppColors.separator,
                        width: all[i] == selected ? 1.2 : 0.5,
                      ),
                    ),
                    child: Text(
                      '${all[i].label} ${counts[all[i]] ?? 0}',
                      style: TextStyle(
                        fontFamily: kFontFamily,
                        fontSize: 14,
                        fontWeight: all[i] == selected
                            ? FontWeight.w600
                            : FontWeight.w400,
                        color: all[i] == selected
                            ? AppColors.accent
                            : AppColors.secondaryLabel,
                        fontFeatures: const <FontFeature>[
                          FontFeature.tabularFigures(),
                        ],
                      ),
                    ),
                  ),
                ),
              ),
            ),
        ],
      ),
    );
  }
}

/// 列表卡片：周期 + 完成徽标 + 三格关键指标 + 相对时间。
class _CycleCard extends StatelessWidget {
  const _CycleCard({required this.cycle, required this.onTap});

  final ReviewCycle cycle;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final ReviewMetrics m = cycle.metrics;

    return PressableCard(
      onTap: onTap,
      child: CardShell(
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: <Widget>[
            Row(
              children: <Widget>[
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: <Widget>[
                      Text(
                        cycle.period,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(
                          fontFamily: kFontFamily,
                          fontSize: 17,
                          fontWeight: FontWeight.w600,
                          color: AppColors.label,
                          letterSpacing: -0.2,
                        ),
                      ),
                      const SizedBox(height: 2),
                      Text(
                        cycle.cycleType.label,
                        style: const TextStyle(
                          fontFamily: kFontFamily,
                          fontSize: 12,
                          color: AppColors.secondaryLabel,
                        ),
                      ),
                    ],
                  ),
                ),
                _CompletedBadge(completed: cycle.completed),
                const SizedBox(width: 4),
                const Icon(
                  CupertinoIcons.chevron_right,
                  size: 16,
                  color: AppColors.tertiaryLabel,
                ),
              ],
            ),
            const SizedBox(height: 12),
            Container(height: 0.5, color: AppColors.separator),
            const SizedBox(height: 12),
            Row(
              children: <Widget>[
                Expanded(
                  child: _MiniMetric(
                    label: '未关闭缺陷',
                    value: '${m.openDefects.total}',
                  ),
                ),
                Expanded(
                  child: _MiniMetric(
                    label: '验证通过率',
                    value: m.verifyPassRate.ratePercent,
                    // 通过率低于 60% 用橙色提醒：这是「复盘里最该动手的项」
                    color: (m.verifyPassRate.rate ?? 1) < 0.6
                        ? AppColors.dueSoon
                        : null,
                  ),
                ),
                Expanded(
                  child: _MiniMetric(
                    label: '模考稳定性',
                    value: m.mockStability == null
                        ? '—'
                        : m.mockStability!.toStringAsFixed(2),
                  ),
                ),
              ],
            ),
            const SizedBox(height: 10),
            Text(
              '生成于 ${_relativeTime(cycle.createdAt)}',
              style: const TextStyle(
                fontFamily: kFontFamily,
                fontSize: 12,
                color: AppColors.tertiaryLabel,
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _MiniMetric extends StatelessWidget {
  const _MiniMetric({required this.label, required this.value, this.color});

  final String label;
  final String value;
  final Color? color;

  @override
  Widget build(BuildContext context) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: <Widget>[
        Text(
          label,
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          style: const TextStyle(
            fontFamily: kFontFamily,
            fontSize: 11,
            color: AppColors.secondaryLabel,
          ),
        ),
        const SizedBox(height: 3),
        Text(
          value,
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          style: TextStyle(
            fontFamily: kFontFamily,
            fontSize: 19,
            fontWeight: FontWeight.w700,
            color: color ?? AppColors.label,
            fontFeatures: const <FontFeature>[FontFeature.tabularFigures()],
          ),
        ),
      ],
    );
  }
}

class _CompletedBadge extends StatelessWidget {
  const _CompletedBadge({required this.completed});

  final bool completed;

  @override
  Widget build(BuildContext context) {
    final Color color =
        completed ? AppColors.normal : AppColors.secondaryLabel;
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 3),
      decoration: BoxDecoration(
        color: color.withValues(alpha: 0.12),
        borderRadius: BorderRadius.circular(6),
      ),
      child: Text(
        completed ? '已完成' : '未读',
        style: TextStyle(
          fontFamily: kFontFamily,
          fontSize: 11,
          fontWeight: FontWeight.w600,
          color: color,
          height: 1.25,
        ),
      ),
    );
  }
}

/// 相对时间：<60s 刚刚 / <60min N 分钟前 / <24h N 小时前 / <30d N 天前 / 更早给日期。
///
/// 未来时间（设备时钟比服务端慢）也会落进 `<= 0` 分支返回「刚刚」，
/// 而不是显示「-3 分钟前」这种让用户困惑的文案。
String _relativeTime(DateTime t) {
  final Duration d = DateTime.now().difference(t);
  if (d.inSeconds <= 60) return '刚刚';
  if (d.inMinutes < 60) return '${d.inMinutes} 分钟前';
  if (d.inHours < 24) return '${d.inHours} 小时前';
  if (d.inDays < 30) return '${d.inDays} 天前';
  return '${t.year}-${_two(t.month)}-${_two(t.day)}';
}

String _two(int v) => v < 10 ? '0$v' : '$v';

/// 错误态：本地复盘读取失败时的提示（含重试）。
class _LoadErrorView extends StatelessWidget {
  const _LoadErrorView({required this.message, required this.onRetry});

  final String message;
  final VoidCallback onRetry;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 32),
      child: Column(
        mainAxisAlignment: MainAxisAlignment.center,
        children: <Widget>[
          const Icon(
            CupertinoIcons.exclamationmark_triangle,
            size: 40,
            color: AppColors.dueSoon,
          ),
          const SizedBox(height: 14),
          const Text(
            '加载失败',
            style: TextStyle(
              fontFamily: kFontFamily,
              fontSize: 17,
              fontWeight: FontWeight.w600,
              color: AppColors.label,
            ),
          ),
          const SizedBox(height: 8),
          Text(
            message,
            textAlign: TextAlign.center,
            style: const TextStyle(
              fontFamily: kFontFamily,
              fontSize: 13,
              height: 1.4,
              color: AppColors.secondaryLabel,
            ),
          ),
          const SizedBox(height: 20),
          CupertinoButton.filled(
            padding: const EdgeInsets.symmetric(horizontal: 26, vertical: 10),
            onPressed: onRetry,
            child: const Text(
              '重试',
              style: TextStyle(
                fontFamily: kFontFamily,
                fontSize: 15,
                fontWeight: FontWeight.w600,
                color: CupertinoColors.white,
              ),
            ),
          ),
        ],
      ),
    );
  }
}
