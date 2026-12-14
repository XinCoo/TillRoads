// 许可缓存与验证门禁决策（m53225 C3 / C4）。
//
// ── 为什么许可缓存放 shared_preferences，而不是 SQLite ─────────────────────
// 许可只关乎「这台设备能不能进 App」，与业务数据无关：换账号（switchApiToken）
// 会清空本地 SQLite 与大部分 prefs 键，但 device_id 与这三个许可键必须保留
// （同一台设备换账号后仍是同一台设备，只是归属换了账号）。
//
// ── 门禁的四种结论（decideLicenseGate）────────────────────────────────────
//   enterToken  没有 token → 走 ApiTokenPage（首次流程）
//   forceVerify 没有许可缓存 / now > license_expires_at → 验证页，不可跳过
//   softVerify  now - last_verified_at > 5 天 → 验证页，可跳过（离线降级）
//   enterApp    以上都不是 → 直接进 App（后台静默续验，见 main.dart）
//
// ── 为什么时间一律用 UTC ────────────────────────────────────────────────────
// prefs 里存的是 `DateTime.toUtc().toIso8601String()`，与后端 timestamptz 的
// ISO 串同形；比较时用 UTC 毫秒数，避免本地时区/夏令时把 5 天算歪。

import 'dart:async';

import 'package:flutter/foundation.dart' show ValueNotifier;
import 'package:shared_preferences/shared_preferences.dart';

/// 许可到期时间（ISO 8601 UTC 串）。
const String kLicenseExpiresAtPrefsKey = 'license_expires_at';

/// 上一次成功联网验证的时间（ISO 8601 UTC 串）。
const String kLastVerifiedAtPrefsKey = 'last_verified_at';

/// 许可有效期缓存天数：上次验证超过 5 天就要重新验证（可离线跳过）。
const Duration kLicenseReverifyAfter = Duration(days: 5);

/// 非 null 时，首页顶部显示「离线模式 · 许可有效至 YYYY-MM-DD」提示条。
///
/// 值为本地缓存的许可到期时间（UTC）。重新验证成功或退出登录时置空。
/// 为什么用全局 ValueNotifier 而不是把参数一层层传给 HomePage：
///   HomePage 由 RootTabs 的 tabBuilder 创建，根门禁与首页之间隔着
///   RootTabs / CupertinoTabView，透传要改 3 个文件的构造函数且每加一个
///   页面都要再透传一次；这里只有一个读方（首页提示条），全局监听最省。
final ValueNotifier<DateTime?> kLicenseOfflineUntil =
    ValueNotifier<DateTime?>(null);

/// 本机缓存的许可状态。
class LicenseCache {
  const LicenseCache({this.licenseExpiresAt, this.lastVerifiedAt});

  /// 许可到期时间（UTC）；null = 从未成功验证过。
  final DateTime? licenseExpiresAt;

  /// 上次成功验证时间（UTC）；null = 从未成功验证过。
  final DateTime? lastVerifiedAt;

  /// [now] 时刻许可是否仍在有效期内。
  bool hasValidLicenseAt(DateTime now) {
    final DateTime? exp = licenseExpiresAt;
    if (exp == null) return false;
    return now.toUtc().isBefore(exp.toUtc());
  }

  /// [now] 时刻许可是否已过期（含从未验证过）。
  bool isExpiredAt(DateTime now) => !hasValidLicenseAt(now);

  /// [now] 时刻是否已超过「5 天需重新验证」的窗口（含从未验证过）。
  bool needsReverifyAt(DateTime now) {
    final DateTime? last = lastVerifiedAt;
    if (last == null) return true;
    return now.toUtc().difference(last.toUtc()) >= kLicenseReverifyAfter;
  }
}

/// 启动时门禁的四种结论。
enum LicenseGateAction {
  /// 没有 token：走现有 ApiTokenPage。
  enterToken,

  /// 强制联网验证（无许可缓存，或 now > license_expires_at），不可跳过。
  forceVerify,

  /// 超过 5 天未验证：弹验证页，但可跳过进入离线降级。
  softVerify,

  /// 直接进 App（后台静默续验）。
  enterApp,
}

/// 纯函数：根据 token 是否存在与本地缓存决定启动门禁走向。
LicenseGateAction decideLicenseGate({
  required bool hasToken,
  required LicenseCache cache,
  required DateTime now,
}) {
  if (!hasToken) return LicenseGateAction.enterToken;
  final DateTime? exp = cache.licenseExpiresAt;
  if (exp == null) return LicenseGateAction.forceVerify;
  if (!now.toUtc().isBefore(exp.toUtc())) return LicenseGateAction.forceVerify;
  if (cache.needsReverifyAt(now)) return LicenseGateAction.softVerify;
  return LicenseGateAction.enterApp;
}

/// 读本机许可缓存（任何异常都回落成「从未验证过」，由门禁走强制验证）。
Future<LicenseCache> readLicenseCache({SharedPreferences? prefs}) async {
  try {
    final SharedPreferences p = prefs ?? await SharedPreferences.getInstance();
    final String? expRaw = p.getString(kLicenseExpiresAtPrefsKey);
    final String? lastRaw = p.getString(kLastVerifiedAtPrefsKey);
    return LicenseCache(
      licenseExpiresAt: _parseUtc(expRaw),
      lastVerifiedAt: _parseUtc(lastRaw),
    );
  } catch (_) {
    return const LicenseCache();
  }
}

DateTime? _parseUtc(String? raw) {
  if (raw == null || raw.trim().isEmpty) return null;
  final DateTime? d = DateTime.tryParse(raw.trim());
  return d?.toUtc();
}

/// 写入许可缓存（成功验证 /auth/verify 后调用）。
Future<void> saveLicenseCache({
  required DateTime? expiresAt,
  required DateTime verifiedAt,
  SharedPreferences? prefs,
}) async {
  final SharedPreferences p = prefs ?? await SharedPreferences.getInstance();
  if (expiresAt == null) {
    await p.remove(kLicenseExpiresAtPrefsKey);
  } else {
    await p.setString(
      kLicenseExpiresAtPrefsKey,
      expiresAt.toUtc().toIso8601String(),
    );
  }
  await p.setString(
    kLastVerifiedAtPrefsKey,
    verifiedAt.toUtc().toIso8601String(),
  );
}

/// 清掉许可缓存（退出登录 / 重新输入 Token / 清除所有数据时调用）。
///
/// 绝不动 `device_id`：设备身份不随账号/登录态变化。
Future<void> clearLicenseCache({SharedPreferences? prefs}) async {
  final SharedPreferences p = prefs ?? await SharedPreferences.getInstance();
  try {
    await p.remove(kLicenseExpiresAtPrefsKey);
    await p.remove(kLastVerifiedAtPrefsKey);
  } catch (_) {
    // 清除失败不影响流程：下次启动读到 null 会走强制验证。
  }
  kLicenseOfflineUntil.value = null;
}

/// `YYYY-MM-DD`（本地时区）：首页离线提示条与设备管理页的「许可有效至」。
String formatLicenseDate(DateTime? d) {
  if (d == null) return '—';
  final DateTime l = d.toLocal();
  final String m = l.month.toString().padLeft(2, '0');
  final String day = l.day.toString().padLeft(2, '0');
  return '${l.year}-$m-$day';
}

/// `YYYY-MM-DD HH:mm`（本地时区）：设备「最后使用时间」。
String formatLicenseDateTime(DateTime? d) {
  if (d == null) return '未知';
  final DateTime l = d.toLocal();
  final String m = l.month.toString().padLeft(2, '0');
  final String day = l.day.toString().padLeft(2, '0');
  final String hh = l.hour.toString().padLeft(2, '0');
  final String mm = l.minute.toString().padLeft(2, '0');
  return '${l.year}-$m-$day $hh:$mm';
}
