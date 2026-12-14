// 设备上限（409 device_limit_exceeded）的解析与弹窗（m53225 C3 / D）。
//
// 为什么要把解析抽成顶层函数：
//   首次输入 Token 页（token 尚未落盘）与启动验证页（已落盘）都要处理 409，
//   两边必须用同一套口径读 `ApiException.body`（后端失败响应把 devices / max
//   放在顶层，见 server/routes/auth_verify.mjs 的 fail()）。

import 'package:flutter/cupertino.dart';

import '../api/api_client.dart' show ApiException;
import '../api/auth_api.dart' show AuthDevice;
import '../theme/app_theme.dart';
import '../utils/license_cache.dart' show formatLicenseDateTime;

/// 从 [ApiException] 里取业务错误码（`body.error`），取不到返回空串。
String licenseErrorCode(ApiException e) {
  final Object? b = e.body;
  if (b is Map && b['error'] is String) return b['error'] as String;
  return '';
}

/// 409 `device_limit_exceeded` 的判定：状态码 409 且业务码匹配。
bool isDeviceLimitExceeded(ApiException e) =>
    e.statusCode == 409 && licenseErrorCode(e) == 'device_limit_exceeded';

/// 403 `license_expired` 的判定。
bool isLicenseExpired(ApiException e) =>
    e.statusCode == 403 && licenseErrorCode(e) == 'license_expired';

/// 401：Token 无效/被撤销。
bool isUnauthorized(ApiException e) => e.statusCode == 401;

/// 从 409 响应体里读设备列表。
List<AuthDevice> devicesFromLicenseError(ApiException e) {
  final Object? b = e.body;
  if (b is Map) {
    final Object? list = b['devices'];
    if (list is List) return list.map(AuthDevice.fromJson).toList();
  }
  return const <AuthDevice>[];
}

/// 从 409 响应体里读设备上限（缺省 3）。
int maxDevicesFromLicenseError(ApiException e) {
  final Object? b = e.body;
  if (b is Map && b['max'] is num) return (b['max'] as num).toInt();
  return 3;
}

/// 设备上限弹窗：列出已登记设备，用户点某一台的「删除」即返回该设备。
///
/// 返回：用户选中的设备；用户点「取消」/ 点空白关闭 → null。
/// 为什么只返回选择、不在这里调删除接口：
///   删除要用「当前要验证的那个 token」——首次输入 Token 时新 token 还没写盘，
///   调用方（验证页 / Token 页）自己持有 token，由它调 AuthApi.removeDeviceWithToken
///   再自动重试，弹窗保持纯 UI、可单独测。
Future<AuthDevice?> showDeviceLimitDialog(
  BuildContext context, {
  required List<AuthDevice> devices,
  required int maxDevices,
}) {
  return showCupertinoDialog<AuthDevice>(
    context: context,
    builder: (BuildContext ctx) => CupertinoAlertDialog(
      title: const Text(
        '设备数量已达上限',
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
            '每账号最多 $maxDevices 台设备。请选择一台不再使用的设备删除，删除后会自动继续验证。',
            style: const TextStyle(
              fontFamily: kFontFamily,
              fontSize: 13,
              height: 1.35,
              color: AppColors.secondaryLabel,
            ),
          ),
          const SizedBox(height: 12),
          if (devices.isEmpty)
            const Text(
              '设备列表为空，请稍后重试。',
              style: TextStyle(
                fontFamily: kFontFamily,
                fontSize: 13,
                color: AppColors.secondaryLabel,
              ),
            )
          else
            for (final AuthDevice d in devices)
              Padding(
                padding: const EdgeInsets.only(bottom: 8),
                child: Row(
                  children: <Widget>[
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: <Widget>[
                          Text(
                            d.displayName,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: const TextStyle(
                              fontFamily: kFontFamily,
                              fontSize: 14,
                              fontWeight: FontWeight.w600,
                              color: AppColors.label,
                            ),
                          ),
                          const SizedBox(height: 2),
                          Text(
                            '最后使用 ${formatLicenseDateTime(d.lastUsedAt)}',
                            style: const TextStyle(
                              fontFamily: kFontFamily,
                              fontSize: 11,
                              color: AppColors.secondaryLabel,
                            ),
                          ),
                        ],
                      ),
                    ),
                    CupertinoButton(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 8,
                        vertical: 4,
                      ),
                      minimumSize: const Size(0, 32),
                      onPressed: () => Navigator.of(ctx).pop(d),
                      child: const Text(
                        '删除',
                        style: TextStyle(
                          fontFamily: kFontFamily,
                          fontSize: 15,
                          fontWeight: FontWeight.w600,
                          color: AppColors.overdue,
                        ),
                      ),
                    ),
                  ],
                ),
              ),
        ],
      ),
      actions: <Widget>[
        CupertinoDialogAction(
          onPressed: () => Navigator.of(ctx).pop(),
          child: const Text(
            '取消',
            style: TextStyle(
              fontFamily: kFontFamily,
              fontSize: 17,
              color: AppColors.accent,
            ),
          ),
        ),
      ],
    ),
  );
}
