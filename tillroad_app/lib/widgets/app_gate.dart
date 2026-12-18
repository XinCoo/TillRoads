// 启动门禁（m53225 C3）：把「有没有 Token → 许可缓存是否有效 → 是否超过 5 天
// 该重新联网验证」四段决策接进 App 根组件（main.dart）。
//
// ── 门禁的四种走向（纯函数 decideLicenseGate，见 utils/license_cache.dart）──
//   enterToken   没有 Token → ApiTokenPage（首次输入 Token 的流程）。
//   forceVerify  无许可缓存 / now ≥ license_expires_at → LicenseVerifyPage，
//                **不可跳过**（许可已过期必须联网验证，失败就进不去）。
//   softVerify   now - last_verified_at ≥ 5 天 → LicenseVerifyPage，可点
//                「跳过验证，离线使用」进入离线降级（顶部提示条）。
//   enterApp     以上都不是 → 直接进 RootTabs；同时后台静默续验一次
//                （成功刷新 last_verified_at 并清掉离线提示条，失败不打扰）。
//
// ── 为什么 kUseMock 要放在最前 ──────────────────────────────────────────────
// widget_test / 演示模式（--dart-define=USE_MOCK=true）不连任何网络，
// 门禁不能把测试与演示拦在许可验证页外面。所以 `if (kUseMock) return RootTabs`。
//
// ── 为什么后台静默续验只针对 enterApp ───────────────────────────────────────
// softVerify / forceVerify 已经由启动验证页显式验证过；只有 enterApp 是
// 「没验证就放行」，需要补一次续验把 last_verified_at 往前推，否则 5 天窗口
// 不会因为用户每天正常打开 App 而顺延。
//
// ── 离线降级 ────────────────────────────────────────────────────────────────
// LicenseVerifyPage 在网络错误且缓存许可未过期时置 kLicenseOfflineUntil，
// 首页顶部据此显示「离线模式 · 许可有效至 YYYY-MM-DD」；后台续验成功或用户
// 重新验证成功后把该值置空。

import 'dart:async' show Timer, unawaited;

import 'package:flutter/cupertino.dart';
import 'package:http/http.dart' as http;

import '../api/api_client.dart' show ApiException;
import '../api/auth_api.dart' show AuthApi, LicenseVerifyResult;
import '../api/user_api.dart' show UserApi, UserProfile;
import '../config/api_config.dart'
    show hasApiToken, kAccountGeneration, kApiToken, kUseMock;
import '../config/device_info.dart' show getDeviceName, getOrCreateDeviceId;
import '../logging/app_logger.dart';
import '../pages/api_token_page.dart';
import '../pages/onboarding_page.dart' show OnboardingPage, isOnboardingDone;
import '../theme/app_theme.dart';
import '../utils/license_cache.dart';
import 'license_gate.dart';
import 'root_tabs.dart' show RootTabs;

/// 应用根门禁：先引导页（一次性）→ 再交给 [ApiTokenGate]（Token + 许可门禁）。
///
/// 原来的 ApiTokenGate 同时兼管「引导页 → Token 页 → RootTabs」；m53225 起
/// 「Token 页 → RootTabs」之间插入了许可门禁，状态机变复杂，拆成两层：
/// 这个外层只管引导标记，内层 [ApiTokenGate] 管 Token 与许可。
class AppGate extends StatefulWidget {
  const AppGate({super.key});

  @override
  State<AppGate> createState() => _AppGateState();
}

class _AppGateState extends State<AppGate> {
  /// `null` = 还在读标记；`true/false` = 已读出。
  bool? _onboardingDone;

  @override
  void initState() {
    super.initState();
    if (kUseMock) {
      _onboardingDone = true;
      return;
    }
    isOnboardingDone().then((bool done) {
      if (!mounted) return;
      setState(() => _onboardingDone = done);
    }).catchError((Object e) {
      AppLogger.instance.warn('APP', '读取引导标记失败，按已完成处理：$e');
      if (mounted) setState(() => _onboardingDone = true);
    });
  }

  @override
  Widget build(BuildContext context) {
    if (kUseMock) {
      return RootTabs(key: ValueKey<int>(kAccountGeneration.value));
    }
    final bool? done = _onboardingDone;
    if (done == null) {
      return const CupertinoPageScaffold(
        backgroundColor: AppColors.groupedBackground,
        child: SizedBox.shrink(),
      );
    }
    if (!done) {
      return OnboardingPage(
        onDone: () => setState(() => _onboardingDone = true),
      );
    }
    return const ApiTokenGate();
  }
}

class ApiTokenGate extends StatefulWidget {
  const ApiTokenGate({super.key});

  @override
  State<ApiTokenGate> createState() => _ApiTokenGateState();
}

class _ApiTokenGateState extends State<ApiTokenGate> {
  /// `null` = 还在读许可缓存；非 null = 已定。
  LicenseGateAction? _action;

  /// 后台静默续验的定时器：enterApp 时排一次（延迟几秒，避开首屏）。
  Timer? _silentVerifyTimer;

  @override
  void initState() {
    super.initState();
    // A3：账号身份真正变化时由门禁统一重建 RootTabs（清保活路由）。
    kAccountGeneration.addListener(_onAccountChanged);
    if (kUseMock) {
      _action = LicenseGateAction.enterApp;
      return;
    }
    unawaited(_decide());
  }

  @override
  void dispose() {
    _silentVerifyTimer?.cancel();
    kAccountGeneration.removeListener(_onAccountChanged);
    super.dispose();
  }

  /// 账号代次变化（真实切号 / 登出）后的根级复位。
  ///
  /// · 登出：token 已清空 → 回 enterToken，显示登录页；
  /// · 切号：token 仍在 → action 不变，但必须 setState，让带代次 key 的
  ///   RootTabs 重建 —— 三个 CupertinoTabView 的 Navigator 连同保活详情页
  ///   一起销毁，这正是项目里没有具名路由时「清栈回首页」的真实做法。
  void _onAccountChanged() {
    if (!mounted || kUseMock) return;
    if (!hasApiToken) {
      _silentVerifyTimer?.cancel();
      setState(() => _action = LicenseGateAction.enterToken);
      return;
    }
    setState(() {});
  }

  /// 读 Token + 许可缓存 → 纯函数决策。任何异常都按「未验证/未通过」处理。
  Future<void> _decide() async {
    bool hasToken = false;
    LicenseCache cache = const LicenseCache();
    try {
      hasToken = hasApiToken;
      cache = await readLicenseCache();
    } catch (e) {
      AppLogger.instance.warn('LICENSE', '读取许可缓存失败：$e');
    }
    if (!mounted) return;
    final LicenseGateAction action = decideLicenseGate(
      hasToken: hasToken,
      cache: cache,
      now: DateTime.now().toUtc(),
    );
    setState(() => _action = action);
    if (action == LicenseGateAction.enterApp) {
      _scheduleSilentVerify();
    }
  }

  /// enterApp 后的后台静默续验：成功后刷新 last_verified_at 并清离线提示条，
  /// 失败（网络/服务端）静默忽略——不打扰已经进入 App 的用户。
  ///
  /// 延迟 2.5s：避开首屏并发请求（首页三路接口 + 首次填充），也不耽误
  /// 用户马上看到界面。
  void _scheduleSilentVerify() {
    _silentVerifyTimer?.cancel();
    _silentVerifyTimer = Timer(const Duration(milliseconds: 2500), () async {
      if (!mounted || kUseMock) return;
      // 任务 P0.4：静默续验顺带结算身份（同一套 POST /auth/verify，不新增
      // 云请求；/me 与 verify 并行，见 verifyLicenseSilently）。失败静默忽略。
      final LicenseVerifyOutcome outcome =
          await verifyLicenseSilently(settleIdentity: settleIdentityFromProfile);
      if (!mounted) return;
      if (outcome.kind == LicenseVerifyOutcomeKind.verified) {
        AppLogger.instance.info('LICENSE', '后台静默续验成功，已顺延 5 天验证窗口');
      }
    });
  }

  /// 验证页 / Token 页放行后回到这里：重新读一次缓存与 Token 再决策。
  /// 正常情况下缓存已被验证流程写好 → enterApp；极端情况（缓存写入失败 →
  /// 没有有效许可）仍会留在 forceVerify，不会误放行。
  void _onEnterRequested() {
    _silentVerifyTimer?.cancel();
    unawaited(_decide());
  }

  @override
  Widget build(BuildContext context) {
    if (kUseMock) {
      return RootTabs(key: ValueKey<int>(kAccountGeneration.value));
    }
    final LicenseGateAction? action = _action;
    if (action == null) {
      return const CupertinoPageScaffold(
        backgroundColor: AppColors.groupedBackground,
        child: SizedBox.shrink(),
      );
    }
    switch (action) {
      case LicenseGateAction.enterToken:
        return ApiTokenPage(onSaved: _onEnterRequested);
      case LicenseGateAction.forceVerify:
        return LicenseVerifyPage(
          allowSkip: false,
          // 任务 P0.4：身份结算在 verifyLicenseWithRetry(settleIdentity:) 里
          // 完成（/me 与 verify 并行），onEnter 只负责放行。
          onEnter: _onEnterRequested,
          onReenterToken: () =>
              setState(() => _action = LicenseGateAction.enterToken),
        );
      case LicenseGateAction.softVerify:
        return LicenseVerifyPage(
          allowSkip: true,
          onEnter: _onEnterRequested,
          onReenterToken: () =>
              setState(() => _action = LicenseGateAction.enterToken),
        );
      case LicenseGateAction.enterApp:
        // A3：代次做 key → 账号切换时整棵 Tab 树重建，清掉旧账号的保活路由。
        return RootTabs(key: ValueKey<int>(kAccountGeneration.value));
    }
  }
}

/// 后台静默续验：与启动验证页走同一套 POST /auth/verify，但**不弹任何界面**
/// （没有 BuildContext）——409 时直接放弃，等用户下次主动操作或启动时再处理。
/// 成功时写入许可缓存并清空离线提示条。
///
/// 任务 P0.4：`settleIdentity` 非空时并行发 GET /me 结算身份（成功 → 写
/// current_user_id；失败只记日志，不影响续验结局）。网关侧与
/// verifyLicenseWithRetry 完全同构：同一轮请求把许可与身份一起结算，
/// 不新增第二次云请求。
///
/// 为什么不复用 verifyLicenseWithRetry：它需要 BuildContext 来弹 409 的设备
/// 列表弹窗；后台静默续验不能弹窗（用户可能正在看别的页面）。
Future<LicenseVerifyOutcome> verifyLicenseSilently({
  Future<void> Function(UserProfile profile)? settleIdentity,
  http.Client? httpClient,
}) async {
  final String token = (kApiToken ?? '').trim();
  if (token.isEmpty) {
    return const LicenseVerifyOutcome(LicenseVerifyOutcomeKind.unauthorized);
  }
  // 与 verifyLicenseWithRetry 相同的并行 /me：失败吞掉，绝不让续验报错。
  final Future<void> meFuture = settleIdentity == null
      ? Future<void>.value()
      : UserApi.fetchMeWithToken(token, httpClient: httpClient)
          .then(settleIdentity)
          .catchError((Object e) {
        AppLogger.instance.warn('LICENSE', '静默续验拉取 /me 失败（身份沿用旧值）：$e');
      });
  try {
    final String deviceId = await getOrCreateDeviceId();
    final String deviceName = getDeviceName();
    final LicenseVerifyResult result = await AuthApi.verify(
      token: token,
      deviceId: deviceId,
      deviceName: deviceName,
      httpClient: httpClient,
    );
    await saveLicenseCache(
      expiresAt: result.licenseExpiresAt,
      verifiedAt: DateTime.now().toUtc(),
    );
    kLicenseOfflineUntil.value = null;
    await meFuture;
    return LicenseVerifyOutcome(
      LicenseVerifyOutcomeKind.verified,
      result: result,
    );
  } on ApiException catch (e) {
    if (e.statusCode == 403) {
      return LicenseVerifyOutcome(
        LicenseVerifyOutcomeKind.expired,
        message: e.message,
      );
    }
    if (e.statusCode == 401) {
      return LicenseVerifyOutcome(
        LicenseVerifyOutcomeKind.unauthorized,
        message: e.message,
      );
    }
    return LicenseVerifyOutcome(
      LicenseVerifyOutcomeKind.failed,
      message: e.message,
    );
  } catch (e) {
    return LicenseVerifyOutcome(
      LicenseVerifyOutcomeKind.failed,
      message: '$e',
    );
  }
}
