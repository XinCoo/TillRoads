import 'dart:async' show unawaited;

import 'package:flutter/cupertino.dart';

import '../api/api_client.dart' show ApiException;
import '../config/api_config.dart';
import '../local/local.dart';
import '../logging/app_logger.dart';
import '../mock/defects_mock.dart';
import '../theme/app_theme.dart';
import '../widgets/common.dart';
import '../widgets/defect_card.dart';
import 'defect_create_page.dart';
import 'defect_detail_page.dart';

/// 缺陷单列表页（FE-03A）。
///
/// 数据来源有两种（由 `kUseMock` 决定）：
///   · `kUseMock == false`（默认）→ 只读本地库
///   · `kUseMock == true` → 使用 `kDefectTickets` 离线演示数据
class DefectsPage extends StatefulWidget {
  const DefectsPage({super.key});

  @override
  State<DefectsPage> createState() => _DefectsPageState();
}

class _DefectsPageState extends State<DefectsPage> {
  DefectFilter _filter = DefectFilter.all;


  /// null = 正在加载；非 null = 已拿到结果（可能是空列表）
  List<DefectTicket>? _all;
  ApiException? _error;

  /// R4a：单 id → sync_state（只含有本地修改的行）。`_conflicts` 是其中有冲突的。
  Map<String, int> _syncStates = const <String, int>{};
  Set<String> _conflicts = const <String>{};

  /// 建单前要拉考试目标/科目，防止连点两次弹两个页面。
  bool _creating = false;

  @override
  void initState() {
    super.initState();
    kLocalDataRevision.addListener(_onLocalDataChanged);
    _load();
  }

  /// 重读本地写队列状态（待同步角标 + 冲突标记）。
  Future<void> _readSyncStates() async {
    try {
      final Map<String, int> states = await WriteQueueStatus.ticketSyncStates();
      final Set<String> conflicts = await WriteQueueStatus.ticketIdsInConflict();
      if (!mounted) return;
      setState(() {
        _syncStates = states;
        _conflicts = conflicts;
      });
    } catch (e) {
      debugPrint('[defects] 同步状态读取失败：$e');
    }
  }

  /// 首次填充 / 后台刷新写完本地表后重读（无需用户下拉）。
  void _onLocalDataChanged() {
    if (!mounted) return;
    unawaited(_readLocal(firstPaint: false));
    unawaited(_readSyncStates());
  }

  @override
  void dispose() {
    kLocalDataRevision.removeListener(_onLocalDataChanged);
    super.dispose();
  }

  /// 加载数据：`kUseMock` 为离线演示分支，其余情况只读本地库。
  Future<void> _load() async {
    if (kUseMock) {
      setState(() {
        _all = null;
        _error = null;
      });
      // 模拟一点延迟，让加载态在离线演示时也能被看到
      await Future<void>.delayed(const Duration(milliseconds: 200));
      if (!mounted) return;
      setState(() => _all = List<DefectTicket>.of(kDefectTickets));
      return;
    }


    await _readLocal(firstPaint: true);
    unawaited(_readSyncStates());
    // 第二轮缺陷单本地化：列表只读本地库。
  }

  /// 本地读取。[firstPaint] 为 true 时才清空 `_all` 进加载态；
  /// 后台刷新触发的重读不能把已有列表清掉（否则会闪一下白屏）。
  Future<void> _readLocal({required bool firstPaint}) async {
    if (firstPaint) {
      setState(() {
        _all = null;
        _error = null;
      });
    }
    try {
      final List<DefectTicket> list = await loadDefectTickets(kDemoUserId);
      AppLogger.instance.info('LOCAL', '读取缺陷单 ${list.length} 条');
      // 本地为空且首次填充还没跑完 → 继续保持加载态（_all 仍为 null）。
      // 直接给空列表会把「还没同步下来」误报成「你确实没有缺陷单」（C5）。
      if (!mounted) return;
      setState(() {
        _all = list;
        _error = null;
      });
    } catch (e) {
      debugPrint('[defects] 本地读取失败：$e');
      if (firstPaint && mounted) setState(() => _all = <DefectTicket>[]);
    }
  }

  List<DefectTicket> get _visible {
    final all = _all;
    if (all == null) return const <DefectTicket>[];
    return all.where((DefectTicket t) => _filter.matches(t)).toList();
  }

  /// 每个分组下的条数（用于 chip 右侧小数字）
  Map<DefectFilter, int> get _counts {
    final all = _all ?? const <DefectTicket>[];
    final Map<DefectFilter, int> result = <DefectFilter, int>{};
    for (final DefectFilter f in DefectFilter.values) {
      result[f] = all.where((DefectTicket t) => f.matches(t)).length;
    }
    return result;
  }

  void _openDetail(DefectTicket ticket) {
    Navigator.of(context).push<void>(
      appRoute<void>(context, DefectDetailPage(ticket: ticket)),
    );
  }

  /// 建单前要先知道「挂到哪个考试目标的哪个科目下」，这两个 id 只能从后端拿。
  ///
  /// R4a：本地优先时改为**先读本地**——离线也能建单（入队，联网再推）。
  /// 本地没同步过这两个目录表时才回落到云端，云端也拿不到就给出可操作提示。
  Future<void> _openCreate() async {
    if (_creating) return;

    if (kUseMock) {
      _toast('当前是离线演示模式（kUseMock=true），建单不会真的提交。');
      return;
    }

    setState(() => _creating = true);
    try {
      String? profileId;
      String examLabel = '考试目标';
      String? subjectId;
      String? subjectName;

      final Map<String, Object?>? profile =
          await loadActiveExamProfile(kDemoUserId);
      if (profile != null) {
        profileId = '${profile['id']}';
        examLabel = '${profile['target_label'] ?? profile['exam_type'] ?? '考试目标'}';
        final Map<String, Object?>? subject =
            await loadFirstSubject(profileId);
        if (subject != null) {
          subjectId = '${subject['id']}';
          subjectName = '${subject['name'] ?? '未命名科目'}';
        }
      }

      if (profileId == null || subjectId == null) {
        if (!mounted) return;
        setState(() => _creating = false);
        _toast('还没有考试目标或科目。请先在首页创建考试目标并添加科目后再建缺陷单。');
        return;
      }

      setState(() => _creating = false);
      if (!mounted) return;

      final bool? created = await Navigator.of(context).push<bool>(
        appRoute<bool>(
          context,
          DefectCreatePage(
            examProfileId: profileId,
            subjectId: subjectId,
            subjectName: '$examLabel · ${subjectName ?? '未命名科目'}',
          ),
        ),
      );
      if (!mounted) return;
      if (created == true) {
        await _load();
        if (!mounted) return;
        _toast(kLocalDbReady ? '缺陷单已保存，联网后会自动同步。' : '缺陷单已创建。');
      }
    } finally {
      if (mounted && _creating) setState(() => _creating = false);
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
              height: 1.4,
            ),
          ),
        ),
        actions: <Widget>[
          CupertinoDialogAction(
            onPressed: () => Navigator.of(ctx).pop(),
            child: const Text(
              '知道了',
              style: TextStyle(fontFamily: kFontFamily),
            ),
          ),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final List<DefectTicket> visible = _visible;

    return CupertinoPageScaffold(
      backgroundColor: AppColors.groupedBackground,
      child: CustomScrollView(
        physics: const BouncingScrollPhysics(
          parent: AlwaysScrollableScrollPhysics(),
        ),
        slivers: <Widget>[
          CupertinoSliverNavigationBar(
            largeTitle: const Text(
              '缺陷单',
              style: TextStyle(
                fontFamily: kFontFamily,
                fontSize: 34,
                fontWeight: FontWeight.w700,
                letterSpacing: 0.37,
                color: AppColors.label,
              ),
            ),
            middle: const Text(
              '缺陷单',
              style: TextStyle(
                fontFamily: kFontFamily,
                fontSize: 17,
                fontWeight: FontWeight.w600,
                color: AppColors.label,
                letterSpacing: -0.4,
              ),
            ),
            trailing: CupertinoButton(
              padding: const EdgeInsets.only(right: 8),
              onPressed: _creating ? null : _openCreate,
              child: const Text(
                '新建',
                style: TextStyle(
                  fontFamily: kFontFamily,
                  fontSize: 17,
                  color: AppColors.accent,
                ),
              ),
            ),
            border: const Border(
              bottom: BorderSide(color: AppColors.separator, width: 0.5),
            ),
          ),
          SliverToBoxAdapter(
            child: Padding(
              padding: const EdgeInsets.fromLTRB(
                AppSpacing.page,
                8,
                AppSpacing.page,
                12,
              ),
              child: FilterChipRow(
                selected: _filter,
                onChanged: (DefectFilter f) => setState(() => _filter = f),
                counts: _counts,
              ),
            ),
          ),
          if (_all == null && _error == null)
            const SliverFillRemaining(
              hasScrollBody: false,
              child: Center(child: CupertinoActivityIndicator(radius: 14)),
            )
          else if (_error != null)
            SliverFillRemaining(
              hasScrollBody: false,
              child: Padding(
                padding: const EdgeInsets.all(AppSpacing.page),
                child: _LoadErrorView(
                  error: _error!,
                  onRetry: _load,
                ),
              ),
            )
          else if (visible.isEmpty)
            SliverFillRemaining(
              hasScrollBody: false,
              child: EmptyState(
                title: '这个分组下没有缺陷单',
                message: '换个筛选条件看看，或者从一次模考、一道错题开始记录。',
                icon: CupertinoIcons.doc_text,
                actionLabel: '全部',
                onAction: () => setState(() => _filter = DefectFilter.all),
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
                  final DefectTicket ticket = visible[index];
                  final int syncState = _syncStates[ticket.id] ?? 0;
                  return DefectCard(
                    ticket: ticket,
                    onTap: () => _openDetail(ticket),
                    // R4a：本地改过但还没推上去 → 角标；撞 409 → 橙色冲突角标。
                    pendingSync: syncState != 0,
                    hasConflict: _conflicts.contains(ticket.id),
                  );
                },
              ),
            ),
        ],
      ),
    );
  }
}

/// 错误态：必须给出「为什么失败」+ 一个可点的重试按钮，
/// 而不是白屏或只有一行「出错了」——任务 D3 明确要求。
class _LoadErrorView extends StatelessWidget {
  const _LoadErrorView({required this.error, required this.onRetry});

  final ApiException error;
  final VoidCallback onRetry;

  @override
  Widget build(BuildContext context) {
    // 传输层失败（后端没起）与业务错误（4xx/5xx）文案要区别对待：
    // 前者要提示"检查后端"，后者要暴露状态码便于排查。
    final String detail = error.isNetworkError
        ? '后端似乎没有运行。启动方式：\nnode scripts/dev-start.mjs'
        : 'HTTP ${error.statusCode}';

    return Center(
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 24),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: <Widget>[
            const Icon(
              CupertinoIcons.exclamationmark_circle,
              size: 40,
              color: AppColors.overdue,
            ),
            const SizedBox(height: 12),
            Text(
              '加载失败',
              style: const TextStyle(
                fontFamily: kFontFamily,
                fontSize: 17,
                fontWeight: FontWeight.w600,
                color: AppColors.label,
              ),
            ),
            const SizedBox(height: 6),
            Text(
              detail,
              textAlign: TextAlign.center,
              style: const TextStyle(
                fontFamily: kFontFamily,
                fontSize: 14,
                color: AppColors.secondaryLabel,
                height: 1.4,
              ),
            ),
            const SizedBox(height: 16),
            CupertinoButton.filled(
              onPressed: onRetry,
              child: const Text(
                '重试',
                style: TextStyle(fontFamily: kFontFamily),
              ),
            ),
          ],
        ),
      ),
    );
  }
}
