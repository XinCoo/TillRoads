// 验证门禁页面 + 「验证 + 409 删设备 + 自动重试」共用流程（m53225 C3 / C4）。
//
// 被两处使用：
//   · 首次输入 Token 页（ApiTokenPage）：token 还没写盘，用新 token 直接验证；
//   · 启动验证页（LicenseVerifyPage）：token 已写盘，用全局 kApiToken 验证。
// 两处都要处理 403 license_expired、409 device_limit_exceeded（删一台再自动重试）
// 与网络错误（离线降级），所以流程抽成 [verifyLicenseWithRetry]。
//
// ── 离线降级口径 ────────────────────────────────────────────────────────────
//   · 网络错误（statusCode == null）且本地缓存的 license_expires_at 未过期
//     → 允许进入 App，并置 kLicenseOfflineUntil（首页顶部显示「离线模式」提示条）；
//   · 网络错误且本地许可已过期 / 没有缓存 → 不允许进入，提示「许可已过期，请联网验证」；
//   · 服务端明确 403 license_expired → 不允许进入（即使本地缓存看起来未过期）。

import 'dart:async';

import 'package:flutter/cupertino.dart';
import 'package:http/http.dart' as http;

import '../api/api_client.dart' show ApiException;
import '../api/auth_api.dart' show AuthApi, AuthDevice, LicenseVerifyResult;
import '../api/user_api.dart' show UserApi, UserProfile;
import '../config/api_config.dart'
    show kApiToken, kApiTimeout, persistCurrentUserId;
import '../config/device_info.dart' show getDeviceName, getOrCreateDeviceId;
import '../local/local.dart' show LocalDb;
import '../logging/app_logger.dart';
import '../theme/app_theme.dart';
import '../utils/license_cache.dart';
import 'device_limit_dialog.dart';

/// 一次「验证（含 409 删设备重试）」的结局。
enum LicenseVerifyOutcomeKind {
  /// 验证成功，缓存已更新。
  verified,

  /// 403 license_expired：许可已过期。
  expired,

  /// 401：Token 无效/被撤销。
  unauthorized,

  /// 409 且用户在设备列表弹窗里点了取消（或弹窗关闭）。
  cancelled,

  /// 网络错误 / 超时（没有任何 HTTP 状态码）→ 调用方决定是否离线降级。
  network,

  /// 其它失败（删除设备失败、5xx 等）。
  failed,
}

/// [verifyLicenseWithRetry] 的返回值。
class LicenseVerifyOutcome {
  const LicenseVerifyOutcome(this.kind, {this.message, this.result});

  final LicenseVerifyOutcomeKind kind;
  final String? message;
  final LicenseVerifyResult? result;
}

/// 把 `/me` 拿到的资料结算成当前用户 id（写内存 + 落盘）。
///
/// P0.5 生产防护：`UserProfile.fromJson` 在 /me 缺 id 时兜底空串；这里在写盘前
/// **显式判空**——绝不把 kDemoUserId 写成空串（否则 `JOIN ... WHERE user_id=''`
/// 会全空，「我的」页也会显示空 id）。身份结算失败不影响许可验证结局。
Future<void> settleIdentityFromProfile(UserProfile profile) async {
  final String id = profile.id.trim();
  if (id.isEmpty) return;
  await persistCurrentUserId(id);
  // 阶段4：身份结算成功后切到该账号的独立库。旧库文件保留，切回可恢复。
  // P0 F3：默认演示 id 的 userKey 也为空，同样跳过，不回落到 default 空库。
  await LocalDb.instance.switchToUserIfIdentified(id);
}

/// 用 [token] 验证许可并登记设备；遇到 409 设备上限时弹列表让用户删一台，
/// 删除成功后自动重试 verify（最多循环到用户取消或成功）。
///
/// 成功时写入许可缓存并清掉离线提示条。
///
/// 任务 P0.4：`settleIdentity` 非空时，与 POST /auth/verify **并行**发 GET /me
/// （同一轮门禁把许可与身份一起结算，消灭旧流程「verify 成功后再补一刀 /me」
/// 的第二次云请求）。/me 失败**不影响验证结局**：身份 settle 失败只记日志，
/// 「我的」页会显示占位（或沿用上次的 current_user_id）。/me 与 verify 的
/// 401 结论互不一致时（极罕见的 token 中途失效），以 verify 的结局为准，
/// /me 的异常同样只记日志。
Future<LicenseVerifyOutcome> verifyLicenseWithRetry(
  BuildContext context, {
  required String token,
  required String deviceId,
  required String deviceName,
  Duration timeout = kApiTimeout,
  Future<void> Function(UserProfile profile)? settleIdentity,
  http.Client? httpClient,
}) async {
  // 任务 P0.4：身份 settle（GET /me → persistCurrentUserId）与 verify 并行发。
  // Future 在轮询循环外创建——409 重试会进入下一轮循环，若把创建放在循环内，
  // 每轮都会再发一次 /me。失败被完整吞掉：身份结算失败绝不能让验证页报错。
  final Future<void> meFuture = settleIdentity == null
      ? Future<void>.value()
      : UserApi.fetchMeWithToken(
          token,
          timeout: timeout,
          httpClient: httpClient,
        ).then(settleIdentity).catchError((Object e) {
          AppLogger.instance.warn('LICENSE', '验证成功后拉取 /me 失败（身份沿用旧值）：$e');
        });
  // 409 的删除重试是有界的：每轮用户必须显式选一台删除才继续；
  // 加一个硬上限防止后端异常反复 409 造成无限循环。
  for (int attempt = 0; attempt < 8; attempt++) {
    try {
      final LicenseVerifyResult result = await AuthApi.verify(
        token: token,
        deviceId: deviceId,
        deviceName: deviceName,
        timeout: timeout,
        httpClient: httpClient,
      );
      await saveLicenseCache(
        expiresAt: result.licenseExpiresAt,
        verifiedAt: DateTime.now().toUtc(),
      );
      kLicenseOfflineUntil.value = null;
      // 任务 P0.4：等并行的 /me 结算完再放行（几乎总是已完成）。meFuture
      // 内部已吞掉一切异常，这里 await 不会抛。
      await meFuture;
      AppLogger.instance.info(
        'LICENSE',
        '验证成功：设备数 ${result.deviceCount}，许可有效至 ${formatLicenseDate(result.licenseExpiresAt)}',
      );
      return LicenseVerifyOutcome(
        LicenseVerifyOutcomeKind.verified,
        result: result,
      );
    } on ApiException catch (e) {
      if (isDeviceLimitExceeded(e)) {
        if (!context.mounted) {
          return LicenseVerifyOutcome(
            LicenseVerifyOutcomeKind.failed,
            message: e.message,
          );
        }
        final List<AuthDevice> devices = devicesFromLicenseError(e);
        final int maxDevices = maxDevicesFromLicenseError(e);
        final AuthDevice? chosen = await showDeviceLimitDialog(
          context,
          devices: devices,
          maxDevices: maxDevices,
        );
        if (chosen == null) {
          return LicenseVerifyOutcome(
            LicenseVerifyOutcomeKind.cancelled,
            message: '未选择要删除的设备',
          );
        }
        try {
          await AuthApi.removeDeviceWithToken(
            token,
            chosen.id,
            timeout: timeout,
            httpClient: httpClient,
          );
          AppLogger.instance.info(
            'LICENSE',
            '已删除设备 ${chosen.displayName}，自动重试验证',
          );
        } on ApiException catch (delErr) {
          return LicenseVerifyOutcome(
            LicenseVerifyOutcomeKind.failed,
            message: '删除设备失败：${delErr.message}',
          );
        }
        continue; // 删除成功 → 自动重试 verify
      }
      if (isLicenseExpired(e)) {
        AppLogger.instance.warn('LICENSE', '验证失败：403 license_expired');
        return LicenseVerifyOutcome(
          LicenseVerifyOutcomeKind.expired,
          message: e.message,
        );
      }
      if (isUnauthorized(e)) {
        AppLogger.instance.warn('LICENSE', '验证失败：401 Token 无效');
        return LicenseVerifyOutcome(
          LicenseVerifyOutcomeKind.unauthorized,
          message: e.message,
        );
      }
      if (e.statusCode == null) {
        AppLogger.instance.warn('LICENSE', '验证失败（网络）：${e.message}');
        return LicenseVerifyOutcome(
          LicenseVerifyOutcomeKind.network,
          message: e.message,
        );
      }
      AppLogger.instance.warn('LICENSE', '验证失败：${e.statusCode} ${e.message}');
      return LicenseVerifyOutcome(
        LicenseVerifyOutcomeKind.failed,
        message: e.message,
      );
    } catch (e) {
      AppLogger.instance.warn('LICENSE', '验证出错：$e');
      return LicenseVerifyOutcome(
        LicenseVerifyOutcomeKind.failed,
        message: '验证过程出错：$e',
      );
    }
  }
  return const LicenseVerifyOutcome(
    LicenseVerifyOutcomeKind.failed,
    message: '设备删除后仍然无法通过验证，请稍后重试',
  );
}

/// 启动验证页：自动调 /auth/verify，按结局决定放行或拦截。
///
/// 参数：
///   · [allowSkip]：超过 5 天未验证（softVerify）时为 true，可点「跳过验证，离线使用」；
///     无缓存 / 已过期（forceVerify）时为 false，不存在跳过入口。
///   · [onEnter]：允许进入 App（成功，或离线降级）。
///   · [onReenterToken]：Token 无效（401）时回到输入 Token 页。
class LicenseVerifyPage extends StatefulWidget {
  const LicenseVerifyPage({
    super.key,
    required this.allowSkip,
    required this.onEnter,
    required this.onReenterToken,
  });

  final bool allowSkip;
  final VoidCallback onEnter;
  final VoidCallback onReenterToken;

  @override
  State<LicenseVerifyPage> createState() => _LicenseVerifyPageState();
}

/// 页面当前展示的状态。
enum _VerifyView { verifying, expired, unauthorized, networkBlocked, error }

class _LicenseVerifyPageState extends State<LicenseVerifyPage> {
  _VerifyView _view = _VerifyView.verifying;
  String? _message;

  /// 本地缓存许可到期时间（跳过验证前展示用）。
  DateTime? _cachedExpiry;

  @override
  void initState() {
    super.initState();
    unawaited(_start());
  }

  Future<void> _start() async {
    if (mounted) {
      setState(() {
        _view = _VerifyView.verifying;
        _message = null;
      });
    }
    final LicenseCache cache = await readLicenseCache();
    _cachedExpiry = cache.licenseExpiresAt;
    final String token = (kApiToken ?? '').trim();
    if (token.isEmpty) {
      widget.onReenterToken();
      return;
    }
    final String deviceId = await getOrCreateDeviceId();
    final String deviceName = getDeviceName();
    final LicenseVerifyOutcome outcome = await verifyLicenseWithRetry(
      context,
      token: token,
      deviceId: deviceId,
      deviceName: deviceName,
      // 任务 P0.4：单门禁身份结算——verify 成功的同一轮里（/me 已并行发出）
      // 把真实 user id 写进 current_user_id。这是全应用唯一的生产写入点：
      // api_token_page 不再自己拉 /me（P0.5），profile_page 的兜底写入保留。
      settleIdentity: settleIdentityFromProfile,
    );
    if (!mounted) return;
    switch (outcome.kind) {
      case LicenseVerifyOutcomeKind.verified:
        widget.onEnter();
        return;
      case LicenseVerifyOutcomeKind.expired:
        setState(() {
          _view = _VerifyView.expired;
          _message = '许可已过期，请联系管理员';
        });
        return;
      case LicenseVerifyOutcomeKind.unauthorized:
        setState(() {
          _view = _VerifyView.unauthorized;
          _message = outcome.message ?? 'Token 无效或已过期（401）';
        });
        return;
      case LicenseVerifyOutcomeKind.network:
        final DateTime now = DateTime.now().toUtc();
        if (cache.hasValidLicenseAt(now)) {
          // 离线降级：本地缓存的许可还没过期 → 允许进入，显示离线提示条。
          kLicenseOfflineUntil.value = cache.licenseExpiresAt;
          AppLogger.instance.info('LICENSE', '网络不可用，许可未过期 → 离线模式进入');
          widget.onEnter();
          return;
        }
        setState(() {
          _view = _VerifyView.networkBlocked;
          _message = '许可已过期，请联网验证';
        });
        return;
      case LicenseVerifyOutcomeKind.cancelled:
        setState(() {
          _view = _VerifyView.error;
          _message = '未删除设备，无法完成验证。可点「重新验证」再次尝试。';
        });
        return;
      case LicenseVerifyOutcomeKind.failed:
        setState(() {
          _view = _VerifyView.error;
          _message = outcome.message ?? '验证失败，请稍后重试';
        });
        return;
    }
  }

  void _skipOffline() {
    final DateTime? exp = _cachedExpiry;
    if (exp != null) {
      kLicenseOfflineUntil.value = exp;
      AppLogger.instance.info(
        'LICENSE',
        '用户跳过验证，离线使用至 ${formatLicenseDate(exp)}',
      );
    }
    // 任务 P0.4：离线跳过走的是本地缓存路径，没有 verify 成功回调，身份不在此
    // 结算（缓存里的 current_user_id 上次启动已由 initializeCurrentUserId 恢复）。
    widget.onEnter();
  }

  @override
  Widget build(BuildContext context) {
    final bool canSkip =
        widget.allowSkip &&
        _cachedExpiry != null &&
        DateTime.now().toUtc().isBefore(_cachedExpiry!.toUtc());

    return CupertinoPageScaffold(
      backgroundColor: AppColors.groupedBackground,
      child: SafeArea(
        child: Center(
          child: SingleChildScrollView(
            padding: const EdgeInsets.symmetric(horizontal: 28, vertical: 32),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: <Widget>[
                Icon(
                  _view == _VerifyView.expired
                      ? CupertinoIcons.lock_fill
                      : CupertinoIcons.checkmark_shield,
                  size: 56,
                  color: _view == _VerifyView.expired
                      ? AppColors.overdue
                      : AppColors.accent,
                ),
                const SizedBox(height: 20),
                const Text(
                  '许可验证',
                  style: TextStyle(
                    fontFamily: kFontFamily,
                    fontSize: 24,
                    fontWeight: FontWeight.w700,
                    color: AppColors.label,
                  ),
                ),
                const SizedBox(height: 10),
                if (_view == _VerifyView.verifying) ...<Widget>[
                  const CupertinoActivityIndicator(radius: 10),
                  const SizedBox(height: 12),
                  const Text(
                    '正在联网验证本机许可…',
                    textAlign: TextAlign.center,
                    style: TextStyle(
                      fontFamily: kFontFamily,
                      fontSize: 14,
                      color: AppColors.secondaryLabel,
                    ),
                  ),
                ] else ...<Widget>[
                  Text(
                    _message ?? '',
                    textAlign: TextAlign.center,
                    style: TextStyle(
                      fontFamily: kFontFamily,
                      fontSize: 15,
                      height: 1.4,
                      color: _view == _VerifyView.expired
                          ? AppColors.overdue
                          : AppColors.label,
                    ),
                  ),
                  const SizedBox(height: 24),
                  if (_view == _VerifyView.unauthorized)
                    CupertinoButton.filled(
                      onPressed: widget.onReenterToken,
                      child: const Text('重新输入 Token'),
                    )
                  else
                    CupertinoButton.filled(
                      onPressed: _start,
                      child: const Text('重新验证'),
                    ),
                ],
                if (canSkip) ...<Widget>[
                  const SizedBox(height: 12),
                  CupertinoButton(
                    padding: const EdgeInsets.symmetric(
                      vertical: 8,
                      horizontal: 12,
                    ),
                    onPressed: _skipOffline,
                    child: Text(
                      '跳过验证，离线使用（许可有效至 ${formatLicenseDate(_cachedExpiry)}）',
                      textAlign: TextAlign.center,
                      style: const TextStyle(
                        fontFamily: kFontFamily,
                        fontSize: 14,
                        color: AppColors.accent,
                      ),
                    ),
                  ),
                ],
              ],
            ),
          ),
        ),
      ),
    );
  }
}
