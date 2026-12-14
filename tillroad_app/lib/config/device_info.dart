// 设备标识与设备名（m53225 C1）。
//
// 为什么不引 device_info_plus / uuid：
//   本轮硬约束「不引新依赖」。设备 id 只需要「同一台设备每次生成同一个
//   唯一串」，UUID v4 形态用 dart:math 的 Random.secure() 就够；设备名用
//   dart:io 的 Platform 拼装，拿不到机型时回落通用名。

import 'dart:io' show Platform;
import 'dart:math';

import 'package:shared_preferences/shared_preferences.dart';

/// device_id 在 shared_preferences 里的键名。
///
/// 切换 Token / 清缓存时**必须保留**：设备身份不随账号变化，
/// 同一台设备换账号登后仍是同一台设备（只是归属换了账号）。
const String kDeviceIdPrefsKey = 'device_id';

/// 取本机设备 id；没有就生成一个 UUID v4 形态的随机串并落盘。
///
/// 传 [prefs] 可注入（单测用）；不传就取全局单例。
Future<String> getOrCreateDeviceId({SharedPreferences? prefs}) async {
  final SharedPreferences p = prefs ?? await SharedPreferences.getInstance();
  final String? existing = p.getString(kDeviceIdPrefsKey);
  if (existing != null && existing.trim().isNotEmpty) {
    return existing.trim();
  }
  final String id = _generateUuidV4();
  await p.setString(kDeviceIdPrefsKey, id);
  return id;
}

/// 生成一个 UUID v4 形态的字符串（8-4-4-4-12 小写十六进制）。
String _generateUuidV4() {
  final Random random = Random.secure();
  final List<int> bytes = List<int>.generate(16, (_) => random.nextInt(256));
  // version 4（高 4 位为 0100）与 RFC 4122 variant（高 2 位为 10）。
  bytes[6] = (bytes[6] & 0x0f) | 0x40;
  bytes[8] = (bytes[8] & 0x3f) | 0x80;
  final String hex = bytes
      .map((int b) => b.toRadixString(16).padLeft(2, '0'))
      .join();
  return '${hex.substring(0, 8)}-${hex.substring(8, 12)}-'
      '${hex.substring(12, 16)}-${hex.substring(16, 20)}-'
      '${hex.substring(20)}';
}

/// 人类可读的设备名，用于设备管理列表（如 "Android 13 · 设备"）。
///
/// 不引第三方插件拿不到厂商机型，因此只拼平台与系统版本；
/// 任何平台调用异常都回落成一个通用名，绝不抛给调用方。
String getDeviceName() {
  try {
    final String os = Platform.operatingSystem.toLowerCase();
    final String raw = Platform.operatingSystemVersion.trim();
    final String version = _extractVersion(raw);
    switch (os) {
      case 'android':
        return version.isEmpty ? 'Android Device' : 'Android $version · 设备';
      case 'ios':
        return version.isEmpty ? 'iOS Device' : 'iOS $version · 设备';
      case 'windows':
        return 'Windows 设备';
      case 'macos':
        return 'macOS 设备';
      case 'linux':
        return 'Linux 设备';
      default:
        return '未知设备';
    }
  } catch (_) {
    return 'Android Device';
  }
}

/// 从 `Platform.operatingSystemVersion` 里抽出版本号：
/// 只接受以数字开头且形如 `13` / `13.0.1` 的片段，避免把整段 build 信息
/// 当成版本号拼进设备名（太长且含构建指纹）。
String _extractVersion(String raw) {
  for (final String token in raw.split(RegExp(r'\s+'))) {
    if (RegExp(r'^\d+(\.\d+){0,2}$').hasMatch(token) &&
        token.length <= 12) {
      return token;
    }
  }
  return '';
}