// 应用身份信息：展示名 + 运行时版本号。
//
// 为什么版本号运行时读取：
//   构建号（versionCode）由 `scripts/build-release.sh` / `.ps1` 按 git commit
//   count 注入，版本名来自 pubspec.yaml；两者在运行时经 package_info_plus
//   一次性取回，不再需要在 `app_info.dart` 里硬编码一份常量与 pubspec 同步
//   （那份常量曾导致导出日志/关于页版本号失真，见 README「发版铁律」旧注）。
//
// 只在加载失败（原生通道不可用、单元测试无 platform 实现等）时回落到
// `0.0.0+0` 并用 AppLogger.warn 留痕（logger 不 import 本文件，无循环依赖）。

import 'package:package_info_plus/package_info_plus.dart';

import '../logging/app_logger.dart';

/// 应用展示名（保持不变，构建期常量）。
const String kAppName = '题路 TillRoad';

/// 运行时版本号：`版本名+构建号`（如 `1.2.9+53`）。
///
/// 版本名来自 pubspec.yaml 的 `version:` 前半段，构建号来自
/// `flutter build --build-number`（发布脚本自动取自 git commit count）。
/// 获取失败时返回 `0.0.0+0` 并记一条 AppLogger.warn。
Future<String> getAppVersion() async {
  try {
    final PackageInfo info = await PackageInfo.fromPlatform();
    return '${info.version}+${info.buildNumber}';
  } catch (e) {
    AppLogger.instance.warn('APP', '版本号读取失败，回落 0.0.0+0：$e');
    return '0.0.0+0';
  }
}
