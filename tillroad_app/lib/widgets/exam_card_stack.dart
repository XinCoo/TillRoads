import 'package:flutter/cupertino.dart';

import '../theme/app_theme.dart';
import 'exam_flip_card.dart';

/// 卡片容器的两种形态（m36083 第 2 批 E）。
///
/// [stacked]  —— iOS 通知面板式堆叠：当前卡完整显示，后面两张各露出 12px 层差，
///               缩放 0.95 / 0.90，超过 3 张时第三层右上角挂「+N」。
/// [expanded] —— 全部卡片竖排展开，间距 8px，每张都能点、能长按。
enum CardStackState { stacked, expanded }

/// 形态切换（堆叠 ⇄ 展开）的动画时长与曲线（E4：300ms + easeOutBack）。
const Duration _kMorphDuration = Duration(milliseconds: 300);

/// Reduce Motion 下的形态切换时长（G2：改为 180ms 纯淡入淡出）。
const Duration _kReduceMorphDuration = Duration(milliseconds: 180);

/// 展开态相邻卡片的间距（E3：8px，比堆叠态的 12px 层差更紧凑）。
const double _kExpandedGap = 8.0;

/// 切换卡片的位移阈值：横向位移超过卡片宽度的 30% 才算「要换一张」（F2）。
const double _kSwipeFraction = 0.30;

/// 切换卡片的速度阈值：超过 300px/s 的轻扫也换一张（F2，写死不靠运气）。
const double _kSwipeVelocity = 300.0;

/// 堆叠态最多同时露出的卡片数（第 3 层之后收成「+N」）。
const int _kStackVisible = 3;

/// 首页「考试目标」卡片容器（m29656 任务 B → m36083 第 2 批重构）。
///
/// 与上一版的区别（m36083 第 2 批硬要求）：
///   1. **可选形态**：默认堆叠（iOS 通知面板），底部按钮可展开成竖排列表；
///   2. **左右滑循环**：不是 PageView 的「到头就顶住」，而是 `(index ± 1 + N) % N`，
///      第一张右滑回到最后一张；
///   3. **阈值写死**：位移 > 卡片宽度 30% 或速度 > 300px/s 才换卡，否则弹回原卡；
///   4. **单卡退化**：只有一张时不堆叠、不显示展开按钮、横向拖动直接 return。
///
/// 为什么不再用 PageView（上一版的理由在循环需求下失效）：
///   PageView 用 itemCount 承载固定页数，天然不支持「最后一张往右滑到第一张」；
///   做无限循环要么复制首尾页（会导致卡片状态错挂），要么自己接管滚动。
///   本版改为 Stack + AnimatedPositioned 自行驱动位置，循环只体现在索引取模上，
///   并且能同时满足「堆叠 ⇄ 展开」的形态过渡（同一批控件只改 top/scale）。
///
/// 手势互斥（G / 沿用 m29656 B6）：
///   卡片内的 Tap（翻转）/ LongPress（编辑）由 `ExamFlipCard` 自己识别，
///   本组件只注册 `onHorizontalDrag*`。三者进同一个手势竞技场：拖拽需要先超过
///   kTouchSlop 才可能胜出，因此单击与滑动、长按与滑动不会同时触发。
class ExamCardStack extends StatefulWidget {
  const ExamCardStack({
    super.key,
    required this.profiles,
    required this.onEdit,
    required this.daysUntil,
    this.onOverflowTap,
    this.onIndexChanged,
  }) : assert(profiles.length > 0, '空列表请由调用方渲染空状态');

  /// 全部考试目标（第 0 条在最上层）。
  final List<Map<String, Object?>> profiles;

  /// 长按某张卡（≥500ms）→ 进入编辑。参数是被长按的那条 profile。
  final ValueChanged<Map<String, Object?>> onEdit;

  /// 距考试天数。复用 home_page 的本地时区算法，避免两处口径不一致。
  final int Function(Object? examDate) daysUntil;

  /// 点第三层的「+N」徽标（堆叠超过 3 张时出现）。
  final VoidCallback? onOverflowTap;

  /// 当前卡片变化时回调（父层用它同步「当前是哪一张」）。
  final ValueChanged<int>? onIndexChanged;

  @override
  State<ExamCardStack> createState() => _ExamCardStackState();
}

/// 堆叠态的几何参数（E2）。
class _StackMetrics {
  const _StackMetrics._();

  /// 层间高度差：12px。
  static const double layerGap = 12.0;

  /// 第 2 层缩放。
  static const double scale1 = 0.95;

  /// 第 3 层缩放。
  static const double scale2 = 0.90;
}

class _ExamCardStackState extends State<ExamCardStack> {
  int _index = 0;

  /// 每次切卡 +1：传给所有 `ExamFlipCard`，让它把翻转角与已拉到的进度归零
  /// （m29656 B4「翻转状态不跨卡片保留」）。
  int _flipToken = 0;

  CardStackState _state = CardStackState.stacked;

  /// 拖动过程中的横向位移（松手清零）。
  double _dragDx = 0;

  /// 是否正在拖动：拖动期间位置要跟手，不能用 300ms 动画去追。
  bool _dragging = false;

  @override
  void didUpdateWidget(covariant ExamCardStack oldWidget) {
    super.didUpdateWidget(oldWidget);
    // 列表条数变化（编辑 / 新建 / 删除后刷新）时把索引夹回合法范围。
    if (_index >= widget.profiles.length) {
      _index = widget.profiles.length - 1;
    }
    // 只剩一张时强制回到堆叠态，否则展开态会剩下一个「收起」按钮。
    if (widget.profiles.length == 1 && _state != CardStackState.stacked) {
      _state = CardStackState.stacked;
    }
  }

  bool get _reduceMotion =>
      MediaQuery.maybeOf(context)?.disableAnimations ?? false;

  void _goTo(int next) {
    if (next == _index) return;
    setState(() {
      _index = next;
      // 切卡即复位：滑到下一张时一定是正面（m29656 B4）。
      _flipToken++;
    });
    widget.onIndexChanged?.call(next);
  }

  /// 横向拖动的可用宽度（阈值按它的 30% 算）。
  ///
  /// 用 MediaQuery 而不是 LayoutBuilder：后者要在 build 里回写字段才能给
  /// 手势回调读，容易漏 setState。这里只需要一个够准的近似值。
  double get _cardWidth {
    final double screen = MediaQuery.maybeOf(context)?.size.width ?? 375;
    return (screen - AppSpacing.page * 2).clamp(160.0, 2000.0);
  }

  void _onDragStart(DragStartDetails details) {
    // F3：单卡时横向拖动直接不做任何事。
    if (widget.profiles.length <= 1) return;
    setState(() {
      _dragging = true;
      _dragDx = 0;
    });
  }

  void _onDragUpdate(DragUpdateDetails details) {
    if (widget.profiles.length <= 1 || !_dragging) return;
    setState(() => _dragDx += details.delta.dx);
  }

  void _onDragEnd(DragEndDetails details) {
    if (widget.profiles.length <= 1 || !_dragging) return;

    final double velocity = details.primaryVelocity ?? 0;
    final double width = _cardWidth;
    final bool farEnough = _dragDx.abs() >= width * _kSwipeFraction;
    final bool fastEnough = velocity.abs() >= _kSwipeVelocity;

    // 方向以位移为主、速度为辅；两者矛盾时听位移的（例如快速回扫）。
    final double direction = farEnough ? _dragDx : velocity;
    final int n = widget.profiles.length;

    int next = _index;
    if ((farEnough || fastEnough) && direction != 0) {
      // F1：循环切换 —— 第一张右滑到第 N 张，最后一张左滑回第 1 张。
      next = direction < 0 ? (_index + 1) % n : (_index - 1 + n) % n;
    }

    setState(() {
      _dragging = false;
      _dragDx = 0;
    });
    _goTo(next);
  }

  void _toggleExpanded() {
    setState(() {
      _state = _state == CardStackState.stacked
          ? CardStackState.expanded
          : CardStackState.stacked;
      // 形态切换时把拖动遗留量清掉，避免展开后还带着一个横向偏移。
      _dragDx = 0;
      _dragging = false;
    });
  }

  String _labelOf(Map<String, Object?> profile) {
    final Object? raw = profile['target_label'];
    return (raw is String && raw.trim().isNotEmpty) ? raw.trim() : '我的考试';
  }

  String _dateTextOf(Map<String, Object?> profile) {
    final Object? raw = profile['exam_date'];
    return (raw is String) ? raw.trim() : '';
  }

  Widget _card(int index) {
    final Map<String, Object?> profile = widget.profiles[index];
    return ExamFlipCard(
      // 用 id 做 key：列表刷新时避免把 A 的翻转/进度状态错挂到 B 上。
      key: ValueKey<String>('exam-card-${profile['id'] ?? index}'),
      examProfileId: '${profile['id'] ?? ''}',
      examLabel: _labelOf(profile),
      examDateText: _dateTextOf(profile),
      daysToExam: widget.daysUntil(profile['exam_date']),
      flipResetToken: _flipToken,
      onLongPress: () => widget.onEdit(profile),
    );
  }

  /// 「+N」徽标（E2：堆叠超过 3 张时挂在第三层右上角）。
  ///
  /// 单独做成一个 Positioned 兄弟节点（不放进 `_stackSlot` 的 IgnorePointer）：
  /// 后面几层是不可点的空壳，但徽标本身要能点开「全部考试目标」。
  Widget _overflowBadge(int hidden) {
    return Padding(
      padding: const EdgeInsets.only(top: 10, right: 14),
      child: GestureDetector(
        onTap: widget.onOverflowTap,
        child: Container(
          padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
          decoration: BoxDecoration(
            color: AppColors.accent.withValues(alpha: 0.12),
            borderRadius: BorderRadius.circular(9),
          ),
          child: Text(
            '+$hidden',
            style: const TextStyle(
              fontFamily: kFontFamily,
              fontSize: 11,
              fontWeight: FontWeight.w600,
              color: AppColors.accent,
            ),
          ),
        ),
      ),
    );
  }

  /// 堆叠态的一张卡占位（位置与缩放由调用方给，这里只包交互与圆角裁剪）。
  /// 堆叠态的一张卡占位（位置与缩放由调用方给，这里只包交互与缩放）。
  Widget _stackSlot({
    required Widget child,
    required double scale,
    required bool interactive,
  }) {
    return IgnorePointer(
      ignoring: !interactive,
      child: Transform.scale(
        scale: scale,
        alignment: Alignment.topCenter,
        child: SizedBox(height: kExamFlipCardHeight, child: child),
      ),
    );
  }

  /// 空白卡壳（后面两层用）。
  Widget _emptyShell() {
    return Container(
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
    );
  }

  @override
  Widget build(BuildContext context) {
    final int n = widget.profiles.length;

    // G1/G3：Reduce Motion 下不进堆叠分支（关缩放、关跟手滑动）。
    if (_reduceMotion) return _buildReduceMotion();

    // F3：单卡 —— 不堆叠、不显示展开按钮，与改造前外观一致。
    if (n == 1) {
      return SizedBox(
        height: kExamFlipCardHeight,
        child: Align(alignment: Alignment.topCenter, child: _card(0)),
      );
    }

    final bool expanded = _state == CardStackState.expanded;
    // 拖动期间必须「零时长」，否则位置会追不上手指。
    final Duration morph = _dragging ? Duration.zero : _kMorphDuration;
    final Curve curve = _dragging ? Curves.linear : Curves.easeOutBack;
    final double width = _cardWidth;
    final double progress = (_dragDx.abs() / width).clamp(0.0, 1.0);

    // 循环切换的「下一张」与「下下张」：方向由拖动符号决定，
    // 这样左滑（下一张）与右滑（上一张，可能是最后一张）都能顶上来。
    final int dir = _dragDx <= 0 ? 1 : -1;
    final int incoming = (_index + dir + n) % n;
    final int afterIncoming = (incoming + dir + n) % n;

    final double expandedHeight = n * kExamFlipCardHeight + (n - 1) * _kExpandedGap;
    final double stackedHeight = kExamFlipCardHeight + _StackMetrics.layerGap * 2;
    final double height = expanded ? expandedHeight : stackedHeight;

    final List<Widget> layers = <Widget>[];
    for (int i = 0; i < n; i++) {
      final bool isTop = i == _index;
      final bool isIncoming = i == incoming;
      final bool isAfter = i == afterIncoming;

      double top;
      double scale;
      double dx = 0;
      double opacity = 1;
      bool interactive;
      int hidden = 0;
      if (expanded) {
        // E3：展开态 —— 全部竖排、间距 8px、全部可交互。
        top = i * (kExamFlipCardHeight + _kExpandedGap);
        scale = 1;
        interactive = true;
      } else if (isTop) {
        // 当前卡：跟手横移，滑出时轻微缩小。
        top = 0;
        scale = 1 - 0.05 * progress;
        dx = _dragDx;
        interactive = true;
      } else if (isIncoming) {
        // 顶上来的一张：从 12px 层差升到 0，缩放从 0.95 长到 1。
        top = _StackMetrics.layerGap * (1 - progress);
        scale = _StackMetrics.scale1 + 0.05 * progress;
        interactive = false;
      } else if (isAfter) {
        // 第三层：固定层差；超过 3 张时把「还有几张」挂在它身上。
        top = _StackMetrics.layerGap * 2;
        scale = _StackMetrics.scale2;
        interactive = false;
        hidden = n > _kStackVisible ? n - _kStackVisible : 0;
      } else {
        // 更深的卡：不画（保留占位以便展开时淡入）。
        top = _StackMetrics.layerGap * 2;
        scale = _StackMetrics.scale2;
        opacity = 0;
        interactive = false;
      }

      layers.add(
        AnimatedPositioned(
          // 用固定 key：位置变化走隐式动画，切卡时不重建卡片状态。
          key: ValueKey<String>('slot-$i'),
          duration: morph,
          curve: curve,
          // 横向位移也交给 AnimatedPositioned（left/right 反向偏移 = 纯平移）：
          // 拖动中 morph 为 0 所以跟手；松手后 dx 回 0 就自动获得 300ms easeOutBack 回弹。
          top: top,
          left: dx,
          right: -dx,
          child: AnimatedOpacity(
            duration: morph,
            curve: Curves.easeOut,
            opacity: opacity,
            child: _stackSlot(
              scale: scale,
              interactive: interactive,
              child: isTop || expanded ? _card(i) : _emptyShell(),
            ),
          ),
        ),
      );
      // 「+N」徽标独立成一个可点的层：它不属于被 IgnorePointer 包住的空壳。
      if (!expanded && isAfter && hidden > 0) {
        layers.add(
          AnimatedPositioned(
            key: ValueKey<String>('badge-$i'),
            duration: morph,
            curve: curve,
            top: top,
            left: 0,
            right: 0,
            child: SizedBox(
              height: kExamFlipCardHeight,
              child: _overflowBadge(hidden),
            ),
          ),
        );
      }
    }

    final Widget stack = AnimatedContainer(
      duration: morph,
      curve: curve,
      height: height,
      child: Stack(
        // 层差会让第三层超出布局高度，不能裁掉。
        clipBehavior: Clip.none,
        children: layers,
      ),
    );

    // 展开态不接管横向拖拽：那时用户是在竖向滚动列表，横向手势留给卡片自身。
    final Widget body = expanded
        ? stack
        : GestureDetector(
            behavior: HitTestBehavior.opaque,
            onHorizontalDragStart: _onDragStart,
            onHorizontalDragUpdate: _onDragUpdate,
            onHorizontalDragEnd: _onDragEnd,
            child: stack,
          );

    return Column(
      mainAxisSize: MainAxisSize.min,
      children: <Widget>[
        body,
        const SizedBox(height: 10),
        _buildToggleButton(n),
      ],
    );
  }

  /// 底部「展开 / 收起」按钮（F1）。
  Widget _buildToggleButton(int n) {
    final bool expanded = _state == CardStackState.expanded;
    return CupertinoButton(
      padding: EdgeInsets.zero,
      minimumSize: const Size(double.infinity, 32),
      onPressed: _toggleExpanded,
      child: Row(
        mainAxisAlignment: MainAxisAlignment.center,
        children: <Widget>[
          Text(
            expanded ? '收起' : '展开全部（$n）',
            style: const TextStyle(
              fontFamily: kFontFamily,
              fontSize: 13,
              color: AppColors.accent,
            ),
          ),
          const SizedBox(width: 4),
          Icon(
            expanded
                ? CupertinoIcons.chevron_up
                : CupertinoIcons.chevron_down,
            size: 14,
            color: AppColors.accent,
          ),
        ],
      ),
    );
  }

  /// Reduce Motion（G）：关堆叠缩放、关跟手滑动、展开收起改纯淡入淡出。
  ///
  /// 翻转的「直接换面」在 `ExamFlipCard` 内部降级，不在这里处理。
  Widget _buildReduceMotion() {
    final int n = widget.profiles.length;

    void handleEnd(DragEndDetails details) {
      final double velocity = details.primaryVelocity ?? 0;
      final bool farEnough = _dragDx.abs() >= _cardWidth * _kSwipeFraction;
      final bool fastEnough = velocity.abs() >= _kSwipeVelocity;
      final double direction = farEnough ? _dragDx : velocity;

      int next = _index;
      if ((farEnough || fastEnough) && direction != 0) {
        // 与常规分支同一套循环取模（F1），只是没有跟手过程。
        next = direction < 0 ? (_index + 1) % n : (_index - 1 + n) % n;
      }
      setState(() => _dragDx = 0);
      _goTo(next);
    }

    return Column(
      mainAxisSize: MainAxisSize.min,
      children: <Widget>[
        SizedBox(
          height: kExamFlipCardHeight,
          child: GestureDetector(
            behavior: HitTestBehavior.opaque,
            onHorizontalDragStart:
                n <= 1 ? null : (DragStartDetails d) => _dragDx = 0,
            onHorizontalDragUpdate: n <= 1
                ? null
                : (DragUpdateDetails d) => _dragDx += d.delta.dx,
            onHorizontalDragEnd: n <= 1 ? null : handleEnd,
            child: AnimatedSwitcher(
              duration: _kReduceMorphDuration,
              switchInCurve: Curves.easeOut,
              switchOutCurve: Curves.easeIn,
              // G2：展开收起也走同一条淡入淡出，不做位移与缩放。
              transitionBuilder: (Widget child, Animation<double> animation) =>
                  FadeTransition(opacity: animation, child: child),
              child: KeyedSubtree(
                key: ValueKey<String>('reduce-$_state-$_index'),
                child: Align(
                  alignment: Alignment.topCenter,
                  child: _card(_index),
                ),
              ),
            ),
          ),
        ),
        if (n > 1) ...<Widget>[
          const SizedBox(height: 10),
          _buildToggleButton(n),
        ],
      ],
    );
  }
}
