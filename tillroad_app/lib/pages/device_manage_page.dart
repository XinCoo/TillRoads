// 设备管理页（m53225 D）。
//
// 入口：设置 → 设备管理（settings_page.dart push 进入）。
//
// 数据口径：
//   许可有效期、设备上限与已登记设备全部来自 AuthApi.fetchStatus()
//   （GET /auth/verify-status，带全局 token）。本页不做本地缓存——设备列表是
//   多端共享的状态，进入页面或下拉刷新都重新拉一次，避免展示与服务端漂移。
//
// 关键决策：
//   · 删除必须二次确认：删掉一台设备意味着它下次验证要重新占名额，误触代价大；
//     「本机」也允许删除（后端没有禁止），但弹窗要额外说明「删除后下次验证会
//     重新登记」，不让用户意外把自己踢下线。
//   · 删除成功后只做本地移除并同步 deviceCount，不重新拉整页：少一次请求，
//     也不会出现「刚删完界面闪一下」。
//   · 删除失败用弹窗而不是 toast：403/404 等业务错误需要用户看清楚，toast 3 秒
//     消失容易错过；成功则用 toast 提示即可。
//   · 首屏失败显示「错误文案 + 重试」；已有数据后刷新失败保留旧列表、只提示，
//     不让一次网络抖动把整页清空。
//
// 纯 Cupertino：不使用任何 Material 组件。弹窗里的每个 Text 都显式写
// fontFamily: kFontFamily —— CupertinoButton / CupertinoAlertDialog 会铺自己的
// DefaultTextStyle，继承链在那里断开，不显式写就会丢全局字体。

import 'dart:async';

import 'package:flutter/cupertino.dart';

import '../api/api_client.dart' show ApiException;
import '../api/auth_api.dart' show AuthApi, AuthDevice, LicenseStatus;
import '../config/device_info.dart' show getOrCreateDeviceId;
import '../theme/app_theme.dart';
import '../utils/license_cache.dart'
    show formatLicenseDate, formatLicenseDateTime;
import '../widgets/toast_overlay.dart' show showAppToast;

/// 设备管理页（m53225 D）：查看许可状态与已登记设备、删除设备。
class DeviceManagePage extends StatefulWidget {
  const DeviceManagePage({super.key, this.api});

  /// 可注入的 API 实例（供 widget 测试传 MockClient 用）。
  ///
  /// 不传时页面自建 `AuthApi()`。无论是否注入，页面都在 dispose 时调用
  /// `close()` —— 谁使用、谁负责释放。
  final AuthApi? api;

  @override
  State<DeviceManagePage> createState() => _DeviceManagePageState();
}

class _DeviceManagePageState extends State<DeviceManagePage> {
  late final AuthApi _api;

  /// 最近一次加载成功的许可快照；null = 还没有成功过（首屏加载中 / 首屏失败）。
  LicenseStatus? _status;

  /// 设备列表的本地副本：删除成功后直接从这里摘掉一行。
  List<AuthDevice> _devices = const <AuthDevice>[];

  /// 已使用设备数：展示口径以服务端返回的 deviceCount 为准，删除成功 -1。
  int _deviceCount = 0;

  /// 本机 device_id（来自本地 prefs）；null = 尚未读出或读取失败。
  /// 读不到只是不显示「本机」徽标，不影响列表展示与删除。
  String? _localDeviceId;

  /// 首屏加载失败的错误文案；非 null 时显示错误态 + 重试按钮。
  String? _loadError;

  /// 正在删除的设备行 id（`AuthDevice.id`）；null = 当前没有删除在途。
  /// 用它同时做两件事：禁用全部删除按钮（防连点）+ 只在那一行显示转圈。
  String? _deletingId;

  @override
  void initState() {
    super.initState();
    _api = widget.api ?? AuthApi();
    unawaited(_load());
    unawaited(_resolveLocalDeviceId());
  }

  @override
  void dispose() {
    // 页面自己创建的（或测试注入的）AuthApi 由页面负责关闭，避免泄漏底层 http.Client。
    _api.close();
    super.dispose();
  }

  // ------------------------------------------------------------------ 数据加载

  /// 拉取许可状态与设备列表；同时作为下拉刷新的回调。
  ///
  /// 不向外抛异常：错误都在这里转成 UI 状态，下拉刷新控件不需要额外兜底。
  Future<void> _load() async {
    try {
      final LicenseStatus status = await _api.fetchStatus();
      if (!mounted) return;
      setState(() {
        _status = status;
        _devices = List<AuthDevice>.of(status.devices);
        _deviceCount = status.deviceCount;
        _loadError = null;
      });
    } on ApiException catch (e) {
      if (!mounted) return;
      _onLoadFailed(e.message);
    } catch (e) {
      if (!mounted) return;
      _onLoadFailed('$e');
    }
  }

  void _onLoadFailed(String message) {
    if (_status != null) {
      // 已有数据：保留旧快照，只给轻提示（旧列表仍可删除）。
      showAppToast(context, '刷新失败：$message');
      return;
    }
    setState(() => _loadError = message);
  }

  /// 首屏失败后的「重试」：清掉错误回到加载中，再拉一次。
  void _retry() {
    if (_status != null) return;
    setState(() => _loadError = null);
    unawaited(_load());
  }

  /// 读本机 device_id 用于标记「本机」徽标；失败静默（只是不标）。
  Future<void> _resolveLocalDeviceId() async {
    try {
      final String id = await getOrCreateDeviceId();
      if (!mounted) return;
      setState(() => _localDeviceId = id);
    } catch (_) {
      // prefs 不可用（极少见）：不影响页面其余功能。
    }
  }

  // ------------------------------------------------------------------ 删除流程

  Future<void> _confirmDelete(AuthDevice device) async {
    if (_deletingId != null) return;
    final bool isCurrent =
        _localDeviceId != null && device.deviceId == _localDeviceId;
    final bool? confirmed = await showCupertinoDialog<bool>(
      context: context,
      builder: (BuildContext ctx) => _DeleteDeviceDialog(
        deviceName: device.displayName,
        isCurrent: isCurrent,
      ),
    );
    if (confirmed != true || !mounted) return;
    await _deleteDevice(device);
  }

  Future<void> _deleteDevice(AuthDevice device) async {
    if (_deletingId != null) return;
    setState(() => _deletingId = device.id);
    try {
      final bool deleted = await _api.removeDevice(device.id);
      if (!mounted) return;
      if (!deleted) {
        setState(() => _deletingId = null);
        await _showDeleteFailure('服务端未确认删除（deleted 不为 true），请稍后重试。');
        return;
      }
      setState(() {
        _devices = _devices
            .where((AuthDevice d) => d.id != device.id)
            .toList(growable: false);
        if (_deviceCount > 0) _deviceCount -= 1;
        _deletingId = null;
      });
      showAppToast(context, '已删除设备「${device.displayName}」');
    } on ApiException catch (e) {
      if (!mounted) return;
      setState(() => _deletingId = null);
      await _showDeleteFailure(e.message);
    } catch (e) {
      if (!mounted) return;
      setState(() => _deletingId = null);
      await _showDeleteFailure('删除设备失败：$e');
    }
  }

  /// 删除失败提示。用弹窗而非 toast：失败原因（如 403/404）要照实、完整地给到用户。
  Future<void> _showDeleteFailure(String message) {
    return showCupertinoDialog<void>(
      context: context,
      builder: (BuildContext ctx) => CupertinoAlertDialog(
        title: const Text(
          '删除失败',
          style: TextStyle(
            fontFamily: kFontFamily,
            fontSize: 17,
            fontWeight: FontWeight.w600,
            color: AppColors.overdue,
          ),
        ),
        content: Padding(
          padding: const EdgeInsets.only(top: 8),
          child: Text(
            message,
            textAlign: TextAlign.center,
            style: const TextStyle(
              fontFamily: kFontFamily,
              fontSize: 13,
              height: 1.4,
              color: AppColors.label,
            ),
          ),
        ),
        actions: <Widget>[
          CupertinoDialogAction(
            isDefaultAction: true,
            onPressed: () => Navigator.of(ctx).pop(),
            child: const Text(
              '知道了',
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

  // ------------------------------------------------------------------ 页面构建

  @override
  Widget build(BuildContext context) {
    return CupertinoPageScaffold(
      backgroundColor: AppColors.groupedBackground,
      child: CustomScrollView(
        physics: const BouncingScrollPhysics(
          parent: AlwaysScrollableScrollPhysics(),
        ),
        slivers: <Widget>[
          // 由设置页 push 进入，返回箭头由 CupertinoSliverNavigationBar 自动生成。
          const CupertinoSliverNavigationBar(
            largeTitle: Text(
              '设备管理',
              style: TextStyle(
                fontFamily: kFontFamily,
                fontSize: 34,
                fontWeight: FontWeight.w700,
                letterSpacing: 0.37,
                color: AppColors.label,
              ),
            ),
            border: Border(
              bottom: BorderSide(color: AppColors.separator, width: 0.5),
            ),
          ),
          // 成功加载后（以及错误态）都支持下拉刷新；AlwaysScrollable 保证内容
          // 不满一屏时也能下拉。
          CupertinoSliverRefreshControl(onRefresh: _load),
          ..._buildBodySlivers(),
        ],
      ),
    );
  }

  List<Widget> _buildBodySlivers() {
    final LicenseStatus? status = _status;
    if (status == null) {
      // 还没有成功加载过：要么在转圈，要么首屏就失败了。
      final String? error = _loadError;
      if (error != null) {
        return <Widget>[
          SliverFillRemaining(
            hasScrollBody: false,
            child: Padding(
              padding: const EdgeInsets.all(AppSpacing.page),
              child: _LoadErrorView(message: error, onRetry: _retry),
            ),
          ),
        ];
      }
      return const <Widget>[
        SliverFillRemaining(
          hasScrollBody: false,
          child: Center(child: CupertinoActivityIndicator(radius: 14)),
        ),
      ];
    }

    final List<AuthDevice> devices = _devices;
    return <Widget>[
      SliverToBoxAdapter(
        child: Padding(
          padding: const EdgeInsets.fromLTRB(
            AppSpacing.page,
            12,
            AppSpacing.page,
            0,
          ),
          child: _LicenseInfoCard(status: status, deviceCount: _deviceCount),
        ),
      ),
      const SliverToBoxAdapter(
        child: Padding(
          padding: EdgeInsets.fromLTRB(AppSpacing.page, 20, AppSpacing.page, 8),
          child: Text(
            '已登记设备',
            style: TextStyle(
              fontFamily: kFontFamily,
              fontSize: 13,
              fontWeight: FontWeight.w400,
              color: AppColors.secondaryLabel,
            ),
          ),
        ),
      ),
      if (devices.isEmpty)
        const SliverToBoxAdapter(
          child: Padding(
            padding: EdgeInsets.fromLTRB(
              AppSpacing.page,
              0,
              AppSpacing.page,
              24,
            ),
            child: _EmptyDevicesCard(),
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
            itemCount: devices.length,
            separatorBuilder: (_, _) =>
                const SizedBox(height: AppSpacing.cardGap),
            itemBuilder: (BuildContext context, int index) {
              final AuthDevice device = devices[index];
              final bool isCurrent = _localDeviceId != null &&
                  device.deviceId == _localDeviceId;
              final bool deleting = _deletingId == device.id;
              return _DeviceTile(
                device: device,
                isCurrent: isCurrent,
                deleting: deleting,
                // 有删除在途时禁用所有删除按钮，防连点重复请求。
                onDelete: _deletingId != null
                    ? null
                    : () => _confirmDelete(device),
              );
            },
          ),
        ),
    ];
  }
}

/// 顶部信息卡：许可状态（有效 / 已过期）、有效期至、设备数量。
class _LicenseInfoCard extends StatelessWidget {
  const _LicenseInfoCard({required this.status, required this.deviceCount});

  final LicenseStatus status;
  final int deviceCount;

  @override
  Widget build(BuildContext context) {
    final bool valid = status.licenseValid;
    final Color stateColor = valid ? AppColors.normal : AppColors.overdue;
    final bool atLimit = deviceCount >= status.maxDevices;
    return Container(
      decoration: BoxDecoration(
        color: AppColors.card,
        borderRadius: BorderRadius.circular(AppRadii.card),
        boxShadow: const <BoxShadow>[
          BoxShadow(
            color: Color(0x0F000000),
            blurRadius: 12,
            offset: Offset(0, 2),
          ),
        ],
      ),
      padding: const EdgeInsets.all(AppSpacing.cardPadding),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          Row(
            children: <Widget>[
              Icon(CupertinoIcons.shield_fill, size: 20, color: stateColor),
              const SizedBox(width: 8),
              const Text(
                '许可状态',
                style: TextStyle(
                  fontFamily: kFontFamily,
                  fontSize: 16,
                  fontWeight: FontWeight.w600,
                  color: AppColors.label,
                ),
              ),
              const Spacer(),
              Container(
                padding: const EdgeInsets.symmetric(
                  horizontal: 8,
                  vertical: 3,
                ),
                decoration: BoxDecoration(
                  color: stateColor.withValues(alpha: 0.12),
                  borderRadius: BorderRadius.circular(AppRadii.chip),
                ),
                child: Text(
                  valid ? '有效' : '已过期',
                  style: TextStyle(
                    fontFamily: kFontFamily,
                    fontSize: 12,
                    fontWeight: FontWeight.w600,
                    color: stateColor,
                  ),
                ),
              ),
            ],
          ),
          // 无子节点的 Container 在 Column（横向松约束）里会撑满可用宽度。
          Container(
            height: 0.5,
            margin: const EdgeInsets.symmetric(vertical: 12),
            color: AppColors.separator,
          ),
          _InfoRow(
            label: '有效期至',
            value: formatLicenseDate(status.licenseExpiresAt),
          ),
          const SizedBox(height: 10),
          _InfoRow(
            label: '设备数量',
            value: '已使用 $deviceCount / 最多 ${status.maxDevices} 台',
            // 达到上限时用橙色提醒：再登记新设备会被 409 拒绝。
            valueColor: atLimit ? AppColors.dueSoon : AppColors.label,
          ),
        ],
      ),
    );
  }
}

/// 信息卡里的一行：左标签 + 右值（值可换行，长设备名/长文案不会溢出）。
class _InfoRow extends StatelessWidget {
  const _InfoRow({required this.label, required this.value, this.valueColor});

  final String label;
  final String value;
  final Color? valueColor;

  @override
  Widget build(BuildContext context) {
    return Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: <Widget>[
        Text(
          label,
          style: const TextStyle(
            fontFamily: kFontFamily,
            fontSize: 15,
            color: AppColors.secondaryLabel,
          ),
        ),
        const SizedBox(width: 12),
        Expanded(
          child: Text(
            value,
            textAlign: TextAlign.right,
            style: TextStyle(
              fontFamily: kFontFamily,
              fontSize: 15,
              fontWeight: FontWeight.w600,
              color: valueColor ?? AppColors.label,
            ),
          ),
        ),
      ],
    );
  }
}

/// 单台设备卡片：设备名（+「本机」徽标）、最后使用时间、删除按钮。
class _DeviceTile extends StatelessWidget {
  const _DeviceTile({
    required this.device,
    required this.isCurrent,
    required this.deleting,
    required this.onDelete,
  });

  final AuthDevice device;

  /// 是否当前设备（getOrCreateDeviceId() == device.deviceId）。
  final bool isCurrent;

  /// 这一行是否正在删除（显示转圈代替「删除」文字）。
  final bool deleting;

  /// 为 null 表示按钮禁用（有别的删除在途）。
  final VoidCallback? onDelete;

  @override
  Widget build(BuildContext context) {
    return Container(
      key: ValueKey<String>('device-row-${device.id}'),
      decoration: BoxDecoration(
        color: AppColors.card,
        borderRadius: BorderRadius.circular(AppRadii.card),
        boxShadow: const <BoxShadow>[
          BoxShadow(
            color: Color(0x0F000000),
            blurRadius: 12,
            offset: Offset(0, 2),
          ),
        ],
      ),
      padding: const EdgeInsets.fromLTRB(16, 14, 8, 14),
      child: Row(
        children: <Widget>[
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: <Widget>[
                Row(
                  children: <Widget>[
                    // Flexible：设备名过长时省略，而不是把「本机」徽标挤出去。
                    Flexible(
                      child: Text(
                        device.displayName,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(
                          fontFamily: kFontFamily,
                          fontSize: 16,
                          fontWeight: FontWeight.w600,
                          color: AppColors.label,
                        ),
                      ),
                    ),
                    if (isCurrent) ...<Widget>[
                      const SizedBox(width: 6),
                      Container(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 6,
                          vertical: 2,
                        ),
                        decoration: BoxDecoration(
                          color: AppColors.accent.withValues(alpha: 0.12),
                          borderRadius: BorderRadius.circular(6),
                        ),
                        child: const Text(
                          '本机',
                          style: TextStyle(
                            fontFamily: kFontFamily,
                            fontSize: 11,
                            fontWeight: FontWeight.w600,
                            color: AppColors.accent,
                          ),
                        ),
                      ),
                    ],
                  ],
                ),
                const SizedBox(height: 4),
                Text(
                  '最后使用：${formatLicenseDateTime(device.lastUsedAt)}',
                  style: const TextStyle(
                    fontFamily: kFontFamily,
                    fontSize: 13,
                    color: AppColors.secondaryLabel,
                  ),
                ),
              ],
            ),
          ),
          const SizedBox(width: 4),
          CupertinoButton(
            key: ValueKey<String>('device-delete-${device.id}'),
            padding: const EdgeInsets.symmetric(horizontal: 10),
            minimumSize: const Size(0, 36),
            onPressed: onDelete,
            child: deleting
                ? const CupertinoActivityIndicator(radius: 9)
                : Text(
                    '删除',
                    style: TextStyle(
                      fontFamily: kFontFamily,
                      fontSize: 15,
                      fontWeight: FontWeight.w600,
                      // 禁用态（别的行在删）变灰：明确告诉用户此刻不能点。
                      color: onDelete == null
                          ? AppColors.tertiaryLabel
                          : AppColors.overdue,
                    ),
                  ),
          ),
        ],
      ),
    );
  }
}

/// 设备列表的空态卡片。
class _EmptyDevicesCard extends StatelessWidget {
  const _EmptyDevicesCard();

  @override
  Widget build(BuildContext context) {
    return Container(
      width: double.infinity,
      decoration: BoxDecoration(
        color: AppColors.card,
        borderRadius: BorderRadius.circular(AppRadii.card),
        boxShadow: const <BoxShadow>[
          BoxShadow(
            color: Color(0x0F000000),
            blurRadius: 12,
            offset: Offset(0, 2),
          ),
        ],
      ),
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 28),
      child: const Column(
        children: <Widget>[
          Icon(
            CupertinoIcons.device_laptop,
            size: 36,
            color: AppColors.tertiaryLabel,
          ),
          SizedBox(height: 10),
          Text(
            '暂无已登记的设备',
            textAlign: TextAlign.center,
            style: TextStyle(
              fontFamily: kFontFamily,
              fontSize: 15,
              fontWeight: FontWeight.w600,
              color: AppColors.label,
            ),
          ),
          SizedBox(height: 6),
          Text(
            '下次在本设备上完成验证后会自动登记。',
            textAlign: TextAlign.center,
            style: TextStyle(
              fontFamily: kFontFamily,
              fontSize: 13,
              height: 1.4,
              color: AppColors.secondaryLabel,
            ),
          ),
        ],
      ),
    );
  }
}

/// 首屏加载失败视图：图标 + 标题 + 后端给的原因 + 「重试」。
class _LoadErrorView extends StatelessWidget {
  const _LoadErrorView({required this.message, required this.onRetry});

  final String message;
  final VoidCallback onRetry;

  @override
  Widget build(BuildContext context) {
    return Center(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: <Widget>[
          const Icon(
            CupertinoIcons.exclamationmark_circle,
            size: 40,
            color: AppColors.overdue,
          ),
          const SizedBox(height: 12),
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
          const SizedBox(height: 18),
          CupertinoButton.filled(
            key: const ValueKey<String>('device-retry'),
            onPressed: onRetry,
            child: const Text(
              '重试',
              style: TextStyle(
                fontFamily: kFontFamily,
                fontSize: 15,
                fontWeight: FontWeight.w600,
              ),
            ),
          ),
        ],
      ),
    );
  }
}

/// 删除确认弹窗：标题「删除设备」，内容含设备名；本机额外提示删除后的影响。
///
/// 返回 true = 用户点了「删除」；false / 点空白关闭 = 取消。
/// 只负责确认，不在这里调接口（弹窗保持纯 UI，便于单测与复用）。
class _DeleteDeviceDialog extends StatelessWidget {
  const _DeleteDeviceDialog({required this.deviceName, required this.isCurrent});

  final String deviceName;
  final bool isCurrent;

  @override
  Widget build(BuildContext context) {
    return CupertinoAlertDialog(
      title: const Text(
        '删除设备',
        style: TextStyle(
          fontFamily: kFontFamily,
          fontSize: 17,
          fontWeight: FontWeight.w600,
          color: AppColors.label,
        ),
      ),
      content: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: <Widget>[
          const SizedBox(height: 8),
          Text(
            '确定要删除设备「$deviceName」吗？删除后该设备需要重新验证才能继续使用。',
            style: const TextStyle(
              fontFamily: kFontFamily,
              fontSize: 13,
              height: 1.4,
              color: AppColors.label,
            ),
          ),
          if (isCurrent) ...<Widget>[
            const SizedBox(height: 8),
            const Text(
              '这是当前设备，删除后下次验证会重新登记。',
              style: TextStyle(
                fontFamily: kFontFamily,
                fontSize: 13,
                height: 1.4,
                color: AppColors.dueSoon,
              ),
            ),
          ],
        ],
      ),
      actions: <Widget>[
        CupertinoDialogAction(
          onPressed: () => Navigator.of(context).pop(false),
          child: const Text(
            '取消',
            style: TextStyle(
              fontFamily: kFontFamily,
              fontSize: 17,
              color: AppColors.accent,
            ),
          ),
        ),
        CupertinoDialogAction(
          isDestructiveAction: true,
          onPressed: () => Navigator.of(context).pop(true),
          child: const Text(
            '删除',
            style: TextStyle(
              fontFamily: kFontFamily,
              fontSize: 17,
              fontWeight: FontWeight.w600,
              color: AppColors.overdue,
            ),
          ),
        ),
      ],
    );
  }
}
