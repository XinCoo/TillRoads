import 'package:flutter/cupertino.dart';
import 'package:flutter/physics.dart';
import 'package:flutter/services.dart';

import '../config/api_config.dart' show kDemoUserId;
import '../local/local.dart' show loadExamProfileStats;
import '../theme/app_theme.dart';

/// 单卡固定高度（逻辑像素）。
///
/// 为什么固定而不是让内容撑开：首页的卡片堆叠（`ExamCardStack`）要让后面几层
/// 与当前卡严格对齐，层与层的高度必须由外部约定，否则翻面（正面 44pt 大字、
/// 背面三行小字）会让同一张卡在两个面高度不同，堆叠就会跳动。
///
/// 108 与首页骨架块 `_SkeletonBlock(height: 108)` 取同一个值：加载完成时
/// 从骨架切到真卡不会引起布局位移。
const double kExamFlipCardHeight = 108;

/// 考试目标卡片：正面是「名称 + 距考试天数」，背面是「本地题库统计」。
///
/// 为什么要翻转：
///   首页顶部这块是用户每天第一眼看到的地方。正面放倒计时（最关心的「还有多久考试」），
///   背面放本地题库规模（阶段3 已移除云端学习进度，本地没有分钟/正确率数据）。
///   但塞在一张卡里会挤成一团。翻转让用户在需要时把进度翻出来，不看时又只有倒计时。
///
/// 翻转动效用 3D（rotateY）而不是 crossfade：
///   crossfade 读起来像「内容被换掉了」，而 3D 翻转读起来像「同一张卡翻了一面」，
///   符合 iOS 的空间感。翻页用弹簧（ratio 0.85 / stiffness 220，周期约 424ms），
///   比写死 300ms 的匀速曲线更有「扣上」的手感。
///
/// 无障碍：
///   · 整卡是一个可聚焦控件（Focus + onKeyEvent），键盘 Enter / Space 也能翻；
///   · Semantics(button: true, label: …) 让读屏软件把它当按钮念出来；
///   · 开启「减弱动态效果」（系统设置 → 辅助功能 → 减弱动态效果）时直接切换，
///     不做 3D 旋转（直接换面）。
///
/// 与首页卡片堆叠（ExamCardStack）的分工：
///   · 本组件只负责「一张卡翻面」，不知道自己在第几张；
///   · 长按（≥500ms）通过 onLongPress 上抛给堆叠组件，由它 push 编辑页；
///   · 父层切页时把 flipResetToken +1，本组件据此把翻转角度归零。
class ExamFlipCard extends StatefulWidget {
  const ExamFlipCard({
    super.key,
    required this.examProfileId,
    required this.examLabel,
    required this.examDateText,
    required this.daysToExam,
    this.onLongPress,
    this.flipResetToken = 0,
  });

  /// 考试目标 id（阶段3.5 起用于按目标过滤背面统计，避免多目标串数）。
  final String examProfileId;

  /// 正面标题（考试名称）。
  final String examLabel;

  /// 正面副标题（考试日期，形如 2027-01-04）。
  final String examDateText;

  /// 距离考试的天数。
  /// 距离考试的天数。
  final int daysToExam;

  /// 长按卡片（≥500ms 且几乎没滑动）时回调：父层用它 push 考试目标编辑页。
  ///
  /// 为什么把长按挂在卡片自己的 GestureDetector 上：
  ///   B6 要求「单击翻转 / 长按编辑 / 水平滑动切卡」三者互斥。Tap 与
  ///   LongPress 都属于本卡片的识别器，水平拖拽由外层 PageView 的
  ///   HorizontalDragGestureRecognizer 接管——三者进同一个手势竞技场，
  ///   谁先满足自己的判定条件谁胜出，天然互斥，不需要手写计时器去互锁。
  final VoidCallback? onLongPress;

  /// 翻转状态重置令牌：父层切换到别的卡片时把数字 +1，本组件在
  /// didUpdateWidget 里把翻转角归零（B4：翻转状态不跨卡片保留）。
  final int flipResetToken;

  @override
  State<ExamFlipCard> createState() => _ExamFlipCardState();
}

class _ExamFlipCardState extends State<ExamFlipCard>
    with TickerProviderStateMixin {
  /// 翻转弹簧：任务书 B8 要求 `SpringDescription.withDampingRatio(
  /// ratio: 0.85, stiffness: 220)`，约 400ms。
  ///
  /// 为什么用 `AnimationController.unbounded` + `SpringSimulation`，而不是
  /// 写死 `duration: 400ms` + `CurvedAnimation`：
  ///   弹簧的时长由 mass/stiffness/ratio 决定（周期 2π/√220 ≈ 424ms），
  ///   写死 duration 只能拿到「近似 easeOut」的手感，没有过冲与回弹。
  ///   用 unbounded 是因为弹簧中间值会略微越过 1（ratio 0.85 时约 1.02），
  ///   有界 controller 会把它截断成硬停，弹性就没了。
  static final SpringDescription _kFlipSpring =
      SpringDescription.withDampingRatio(mass: 1, stiffness: 220, ratio: 0.85);

  late final AnimationController _controller = AnimationController.unbounded(
    vsync: this,
    value: 0,
  );

  /// 长按放大：1.0 → 1.02（B5）。独立 controller，与翻转互不干扰。
  late final AnimationController _pressCtrl = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 120),
    lowerBound: 1.0,
    upperBound: 1.02,
    value: 1.0,
  );

  /// 当前考试目标的本地统计（翻到背面时读一次）。null = 还没统计过。
  /// 阶段3.5：三项均严格限定在本目标的科目范围内，切卡后重新统计。
  Map<String, int>? _localStats;

  /// 统计中。
  bool _loadingProgress = false;

  bool get _isBack => _controller.value > 0.5;

  @override
  void dispose() {
    _controller.dispose();
    _pressCtrl.dispose();
    super.dispose();
  }

  @override
  void didUpdateWidget(covariant ExamFlipCard oldWidget) {
    super.didUpdateWidget(oldWidget);
    // B4：翻转状态不跨卡片保留。父层切页时把 flipResetToken +1，
    // 这里把角度与已统计的本地题库数据都归零，保证滑到下一张一定是正面。
    // 直接改字段而不是 setState：didUpdateWidget 之后必然紧跟一次 build。
    if (oldWidget.flipResetToken != widget.flipResetToken) {
      _controller.stop();
      _controller.value = 0;
      _localStats = null;
      _loadingProgress = false;
    }
  }

  Future<void> _flip() async {
    final bool reduceMotion =
        MediaQuery.maybeOf(context)?.disableAnimations ?? false;
    if (reduceMotion) {
      // 减弱动态效果：不做旋转，直接换面。
      _controller.stop();
      setState(() {
        _controller.value = _controller.value > 0.5 ? 0 : 1;
      });
    } else {
      final double from = _controller.value;
      final double to = from > 0.5 ? 0 : 1;
      // animateWith 会接管 controller，等价于 forward/reverse，但走弹簧曲线。
      await _controller.animateWith(
        SpringSimulation(_kFlipSpring, from, to, 0),
      );
    }
    if (_isBack) await _loadLocalStats();
  }

  /// 翻到背面时才统计：正面的倒计时不需要读库。
  /// 三项（题库 / 已练 / 缺陷单）均按 exam_profile_id 关联科目过滤。
  Future<void> _loadLocalStats() async {
    if (_localStats != null || _loadingProgress) return;
    setState(() => _loadingProgress = true);
    try {
      final Map<String, int> stats = await loadExamProfileStats(
        widget.examProfileId,
        userId: kDemoUserId,
      );
      if (!mounted) return;
      setState(() {
        _localStats = stats;
        _loadingProgress = false;
      });
    } catch (_) {
      if (!mounted) return;
      setState(() {
        _localStats = const <String, int>{
          'question_total': 0,
          'practiced_total': 0,
          'defect_total': 0,
        };
        _loadingProgress = false;
      });
    }
  }

  KeyEventResult _onKey(FocusNode node, KeyEvent event) {
    if (event is! KeyDownEvent) return KeyEventResult.ignored;
    if (event.logicalKey == LogicalKeyboardKey.enter ||
        event.logicalKey == LogicalKeyboardKey.space) {
      unawaitedFlip();
      return KeyEventResult.handled;
    }
    return KeyEventResult.ignored;
  }

  void unawaitedFlip() {
    _flip();
  }

  /// 长按按下：立刻给触觉反馈 + 放大到 1.02（B5）。
  void _onLongPressStart(LongPressStartDetails details) {
    HapticFeedback.mediumImpact();
    _pressCtrl.animateTo(1.02);
  }

  /// 松手回弹：缩回 1.0。onLongPress 已在松手时触发过父层回调。
  void _onLongPressEnd(LongPressEndDetails details) {
    _pressCtrl.animateTo(1.0);
  }

  @override
  Widget build(BuildContext context) {
    // 这里的 reduceMotion 只用于「是否要做 3D 翻转」；
    // 实际判断在 _flip() 内部（那时才读得到最新的 MediaQuery）。
    // build 里不需要再算一份，否则 analyzer 会报 unused_local_variable。
    return Semantics(
      button: true,
      label: '考试目标卡片，当前显示${_isBack ? '学习进度' : '考试倒计时'}，按回车或空格切换',
      child: Focus(
        onKeyEvent: _onKey,
        child: GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTap: _flip,
          // B5：长按 ≥500ms（Flutter 的 kLongPressTimeout 正是 500ms）。
          // B6：只有位移 <18px（kTouchSlop）时 LongPress 才可能胜出；一旦
          // 水平位移超过 18px，外层 PageView 的拖拽识别器先赢，
          // onLongPressStart 根本不会触发——这就是「二者互斥」的实现机制。
          onLongPressStart: widget.onLongPress == null
              ? null
              : _onLongPressStart,
          onLongPressEnd: widget.onLongPress == null ? null : _onLongPressEnd,
          onLongPress: widget.onLongPress,
          child: AnimatedBuilder(
            animation: Listenable.merge(<Listenable>[_controller, _pressCtrl]),
            builder: (BuildContext context, Widget? child) {
              // 弹簧会过冲，先钳到 [0,1] 再算角度，否则会翻过头露出镜像面。
              final double t = _controller.value.clamp(0.0, 1.0);
              // 0 → 正面（0 度）；1 → 背面（180 度）。
              final double angle = t * 3.141592653589793;
              final Matrix4 matrix = Matrix4.identity()
                ..setEntry(3, 2, 0.0012)
                ..rotateY(angle)
                // 长按放大 1.02（B5）：放进同一个矩阵，避免为缩放再加一层
                // Transform；两个 controller 由 Listenable.merge 一起驱动。
                ..scale(_pressCtrl.value);
              final Widget face = t > 0.5 ? _buildBack() : _buildFront();
              return Transform(
                alignment: Alignment.center,
                transform: matrix,
                child: Transform(
                  // 背面那一面在 180 度时是镜像的，再转 180 度把它转正。
                  alignment: Alignment.center,
                  transform: Matrix4.identity()
                    ..rotateY(t > 0.5 ? 3.141592653589793 : 0.0),
                  child: face,
                ),
              );
            },
          ),
        ),
      ),
    );
  }

  Widget _buildFront() {
    return _shell(
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.end,
        children: <Widget>[
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min,
              children: <Widget>[
                Text(
                  widget.examLabel,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(
                    fontFamily: kFontFamily,
                    fontSize: 15,
                    fontWeight: FontWeight.w600,
                    color: AppColors.accent,
                    letterSpacing: -0.2,
                  ),
                ),
                const SizedBox(height: 4),
                Text(
                  widget.examDateText.isEmpty
                      ? '距离考试'
                      : '${widget.examDateText} · 距离考试',
                  style: const TextStyle(
                    fontFamily: kFontFamily,
                    fontSize: 13,
                    color: AppColors.secondaryLabel,
                  ),
                ),
              ],
            ),
          ),
          Row(
            crossAxisAlignment: CrossAxisAlignment.baseline,
            textBaseline: TextBaseline.alphabetic,
            children: <Widget>[
              Text(
                '${widget.daysToExam}',
                style: const TextStyle(
                  fontFamily: kFontFamily,
                  fontSize: 44,
                  height: 1,
                  fontWeight: FontWeight.w700,
                  color: AppColors.label,
                  letterSpacing: -1,
                  fontFeatures: <FontFeature>[FontFeature.tabularFigures()],
                ),
              ),
              const SizedBox(width: 4),
              const Padding(
                padding: EdgeInsets.only(bottom: 6),
                child: Text(
                  '天',
                  style: TextStyle(
                    fontFamily: kFontFamily,
                    fontSize: 15,
                    fontWeight: FontWeight.w500,
                    color: AppColors.secondaryLabel,
                  ),
                ),
              ),
            ],
          ),
        ],
      ),
    );
  }

  Widget _buildBack() {
    final Map<String, int>? stats = _localStats;
    return _shell(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisSize: MainAxisSize.min,
        children: <Widget>[
          Row(
            children: <Widget>[
              Expanded(
                child: Text(
                  widget.examLabel,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(
                    fontFamily: kFontFamily,
                    fontSize: 15,
                    fontWeight: FontWeight.w600,
                    color: AppColors.accent,
                    letterSpacing: -0.2,
                  ),
                ),
              ),
              const Text(
                '学习进度',
                style: TextStyle(
                  fontFamily: kFontFamily,
                  fontSize: 13,
                  color: AppColors.secondaryLabel,
                ),
              ),
            ],
          ),
          const SizedBox(height: 10),
          if (_loadingProgress)
            const Row(
              children: <Widget>[
                CupertinoActivityIndicator(radius: 6),
                SizedBox(width: 8),
                Text(
                  '正在统计…',
                  style: TextStyle(
                    fontFamily: kFontFamily,
                    fontSize: 13,
                    color: AppColors.secondaryLabel,
                  ),
                ),
              ],
            )
          else
            Text(
              stats == null
                  ? '本地题库统计不可用'
                  : '题库 ${stats['question_total']} 题 · '
                        '已练 ${stats['practiced_total']} · '
                        '缺陷 ${stats['defect_total']} 单',
              style: const TextStyle(
                fontFamily: kFontFamily,
                fontSize: 13,
                color: AppColors.label,
              ),
            ),
        ],
      ),
    );
  }

  Widget _shell({required Widget child}) {
    return Container(
      height: kExamFlipCardHeight,
      padding: const EdgeInsets.symmetric(
        horizontal: AppSpacing.cardPadding,
        vertical: 18,
      ),
      decoration: BoxDecoration(
        gradient: const LinearGradient(
          begin: Alignment.topLeft,
          end: Alignment.bottomRight,
          colors: <Color>[Color(0xFFEAF2FF), Color(0xFFFFFFFF)],
        ),
        borderRadius: BorderRadius.circular(AppRadii.card),
        boxShadow: const <BoxShadow>[
          BoxShadow(
            color: Color(0x0F000000),
            blurRadius: 12,
            offset: Offset(0, 2),
          ),
        ],
      ),
      child: child,
    );
  }
}
