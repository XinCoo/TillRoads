// 验证门禁与设备管理 API（m53225 C2 / D）。
//
// 端点（后端 server/routes/auth_verify.mjs）：
//   POST   /auth/verify            用**指定 token** 验证许可并登记/刷新本机设备
//   GET    /auth/verify-status     读当前用户的许可有效期与设备列表
//   DELETE /user-devices/:id       删除自己名下的一台设备
//
// 为什么 POST /auth/verify 要带「指定 token」的静态方法：
//   首次输入 token / 切换 token 时，新 token 还没写进全局 `kApiToken`，
//   ApiClient 只会带全局 token，所以这里和 UserApi.fetchMeWithToken 一样
//   直接用 package:http 发请求（不引新依赖）。

import 'dart:async';
import 'dart:convert';

import 'package:http/http.dart' as http;

import '../config/api_config.dart';
import '../logging/app_logger.dart';
import 'api_client.dart' show ApiClient, ApiException, buildApiUri;

/// 一台已登记的设备（`user_devices` 行 → API 白名单形状）。
class AuthDevice {
  const AuthDevice({
    required this.id,
    required this.deviceId,
    this.deviceName,
    this.lastUsedAt,
  });

  /// 行主键（`user_devices.id`，删除时用）。
  final String id;

  /// 客户端生成的设备标识（`device_id`）。
  final String deviceId;

  /// 人类可读设备名（可能为 null）。
  final String? deviceName;

  /// 最后使用时间（UTC）。
  final DateTime? lastUsedAt;

  /// 展示名：优先设备名，其次 device_id 前 8 位。
  String get displayName {
    final String? n = deviceName?.trim();
    if (n != null && n.isNotEmpty) return n;
    return deviceId.length <= 8 ? deviceId : deviceId.substring(0, 8);
  }

  factory AuthDevice.fromJson(Object? raw) {
    final Map<String, Object?> m =
        raw is Map ? raw.cast<String, Object?>() : const <String, Object?>{};
    return AuthDevice(
      id: '${m['id'] ?? ''}',
      deviceId: '${m['device_id'] ?? ''}',
      deviceName: m['device_name'] is String ? m['device_name'] as String : null,
      lastUsedAt: DateTime.tryParse('${m['last_used_at'] ?? ''}')?.toUtc(),
    );
  }
}

/// POST /auth/verify 成功响应。
class LicenseVerifyResult {
  const LicenseVerifyResult({
    required this.licenseExpiresAt,
    required this.deviceCount,
    required this.devices,
  });

  final DateTime? licenseExpiresAt;
  final int deviceCount;
  final List<AuthDevice> devices;

  factory LicenseVerifyResult.fromJson(Object? raw) {
    final Map<String, Object?> m =
        raw is Map ? raw.cast<String, Object?>() : const <String, Object?>{};
    final List<Object?> list =
        m['devices'] is List ? (m['devices'] as List).cast<Object?>() : const <Object?>[];
    return LicenseVerifyResult(
      licenseExpiresAt:
          DateTime.tryParse('${m['license_expires_at'] ?? ''}')?.toUtc(),
      deviceCount: (m['device_count'] as num?)?.toInt() ?? list.length,
      devices: list.map(AuthDevice.fromJson).toList(),
    );
  }
}

/// GET /auth/verify-status 响应。
class LicenseStatus {
  const LicenseStatus({
    required this.licenseExpiresAt,
    required this.licenseValid,
    required this.deviceCount,
    required this.maxDevices,
    required this.devices,
  });

  final DateTime? licenseExpiresAt;
  final bool licenseValid;
  final int deviceCount;
  final int maxDevices;
  final List<AuthDevice> devices;

  factory LicenseStatus.fromJson(Object? raw) {
    final Map<String, Object?> m =
        raw is Map ? raw.cast<String, Object?>() : const <String, Object?>{};
    final List<Object?> list =
        m['devices'] is List ? (m['devices'] as List).cast<Object?>() : const <Object?>[];
    return LicenseStatus(
      licenseExpiresAt:
          DateTime.tryParse('${m['license_expires_at'] ?? ''}')?.toUtc(),
      licenseValid: m['license_valid'] == true,
      deviceCount: (m['device_count'] as num?)?.toInt() ?? list.length,
      maxDevices: (m['max'] as num?)?.toInt() ?? 3,
      devices: list.map(AuthDevice.fromJson).toList(),
    );
  }
}

class AuthApi {
  AuthApi({ApiClient? client}) : _client = client ?? ApiClient();

  final ApiClient _client;

  /// GET /auth/verify-status（使用全局 token）。
  Future<LicenseStatus> fetchStatus() async {
    final Object? raw = await _client.get('/auth/verify-status');
    return LicenseStatus.fromJson(raw);
  }

  /// DELETE /user-devices/:id（使用全局 token）。
  Future<bool> removeDevice(String deviceRowId) async {
    final Object? raw = await _client.delete('/user-devices/$deviceRowId');
    final Map<String, Object?> m =
        raw is Map ? raw.cast<String, Object?>() : const <String, Object?>{};
    return m['deleted'] == true;
  }

  void close() => _client.close();

  // ─────────────────────── 带指定 token 的直连（POST /auth/verify） ────────

  /// 用 [token] 验证许可并登记设备。
  ///
  /// 失败抛 [ApiException]：
  ///   · statusCode 403 → 许可已过期（`license_expired`）
  ///   · statusCode 409 → 设备已达上限（`device_limit_exceeded`，body 含 devices/max）
  ///   · statusCode == null → 网络失败 / 超时（离线降级依据）
  static Future<LicenseVerifyResult> verify({
    required String token,
    required String deviceId,
    String? deviceName,
    Duration timeout = kApiTimeout,
    http.Client? httpClient,
  }) async {
    final String normalized = token.trim();
    if (normalized.isEmpty) {
      throw ApiException('Token 不能为空');
    }
    final http.Client client = httpClient ?? http.Client();
    final bool owned = httpClient == null;
    final Uri uri = buildApiUri(kApiBaseUrl, '/auth/verify');
    try {
      final http.Request request = http.Request('POST', uri);
      request.headers['Accept'] = 'application/json';
      request.headers['Content-Type'] = 'application/json; charset=utf-8';
      request.headers['Authorization'] = 'Bearer $normalized';
      request.body = jsonEncode(<String, Object?>{
        'device_id': deviceId,
        if (deviceName != null && deviceName.trim().isNotEmpty)
          'device_name': deviceName.trim(),
      });
      final http.StreamedResponse response =
          await client.send(request).timeout(timeout);
      final String raw = await response.stream.bytesToString();
      Object? decoded;
      if (raw.isNotEmpty) {
        try {
          decoded = jsonDecode(raw);
        } catch (_) {
          decoded = raw;
        }
      }
      if (response.statusCode >= 200 && response.statusCode < 300) {
        return LicenseVerifyResult.fromJson(decoded);
      }
      final Map<String, Object?> body = decoded is Map
          ? decoded.cast<String, Object?>()
          : const <String, Object?>{};
      final String code = '${body['error'] ?? ''}';
      final String message;
      if (body['message'] is String && (body['message'] as String).isNotEmpty) {
        message = body['message'] as String;
      } else if (response.statusCode == 403 && code == 'license_expired') {
        message = '许可已过期，请联系管理员';
      } else if (response.statusCode == 409 && code == 'device_limit_exceeded') {
        message = '每账号最多 3 台设备，请先删除一台不再使用的设备';
      } else if (response.statusCode == 401) {
        message = 'Token 无效或已过期（401）';
      } else {
        message = '后端返回 ${response.statusCode}';
      }
      AppLogger.instance.warn(
        'LICENSE',
        'POST /auth/verify 失败：${response.statusCode} code=$code',
      );
      throw ApiException(
        message,
        statusCode: response.statusCode,
        body: decoded,
        uri: uri,
      );
    } on TimeoutException {
      throw ApiException(
        '请求超时（${timeout.inSeconds}s），请检查网络后重试',
        uri: uri,
      );
    } on ApiException {
      rethrow;
    } catch (e) {
      throw ApiException('无法连接后端（$e）', uri: uri);
    } finally {
      if (owned) client.close();
    }
  }

  /// 用指定 token 删除设备（首次验证 409 时新 token 尚未写盘）。
  static Future<bool> removeDeviceWithToken(
    String token,
    String deviceRowId, {
    Duration timeout = kApiTimeout,
    http.Client? httpClient,
  }) async {
    final String normalized = token.trim();
    if (normalized.isEmpty) {
      throw ApiException('Token 不能为空');
    }
    final http.Client client = httpClient ?? http.Client();
    final bool owned = httpClient == null;
    final Uri uri = buildApiUri(kApiBaseUrl, '/user-devices/$deviceRowId');
    try {
      final http.Request request = http.Request('DELETE', uri);
      request.headers['Accept'] = 'application/json';
      request.headers['Authorization'] = 'Bearer $normalized';
      final http.StreamedResponse response =
          await client.send(request).timeout(timeout);
      final String raw = await response.stream.bytesToString();
      Object? decoded;
      if (raw.isNotEmpty) {
        try {
          decoded = jsonDecode(raw);
        } catch (_) {
          decoded = raw;
        }
      }
      if (response.statusCode >= 200 && response.statusCode < 300) {
        return decoded is Map && decoded['deleted'] == true;
      }
      throw ApiException(
        '删除设备失败（${response.statusCode}）',
        statusCode: response.statusCode,
        body: decoded,
        uri: uri,
      );
    } on TimeoutException {
      throw ApiException(
        '请求超时（${timeout.inSeconds}s），请检查网络后重试',
        uri: uri,
      );
    } on ApiException {
      rethrow;
    } catch (e) {
      throw ApiException('无法连接后端（$e）', uri: uri);
    } finally {
      if (owned) client.close();
    }
  }
}
