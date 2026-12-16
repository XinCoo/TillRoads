// 应用身份信息：展示名 + 运行时版本号 + 构建指纹。
//
// 为什么版本号运行时读取：
//   构建号（versionCode）由 `scripts/build-release.sh` / `.ps1` 按 git commit
//   count 注入，版本名来自 pubspec.yaml；两者在运行时经 package_info_plus
//   一次性取回，不再需要在 `app_info.dart` 里硬编码一份常量与 pubspec 同步
//   （那份常量曾导致导出日志/关于页版本号失真，见 README「发版铁律」旧注）。
//
// 只在加载失败（原生通道不可用、单元测试无 platform 实现等）时回落到
// `0.0.0+0` 并用 AppLogger.warn 留痕（logger 不 import 本文件，无循环依赖）。
//
// ── 任务 P0.1：构建指纹 ─────────────────────────────────────────────────────
// 「APK 文件名对、启动日志版本还是旧号」的根因：启动日志里的版本号来自
// package_info（versionName 取自 pubspec `version:` 前半段），而该字段常落后
// 于实际发出去的代码。现在启动日志追加一段**构建指纹**——git 短 SHA + 构建
// 渠道，构建期由 --dart-define 注入（build-release.ps1 / .sh 负责），与
// pubspec 无关。核对线上包时以短 SHA 为准：指纹对得上，包就是这份代码构建
// 的，versionName 落没落后不再影响判断。
// 指纹缺失（调试直跑 / 旧脚本构建）时整段省略，日志仍是合法一行。

import 'package:package_info_plus/package_info_plus.dart';

import '../logging/app_logger.dart';

/// 应用展示名（保持不变，构建期常量）。
const String kAppName = '题路 TillRoad';

/// 构建渠道（任务 P0.1）：release 脚本注入 `--dart-define=BUILD_CHANNEL=release`；
/// 调试直跑（未注入）时为空串，指纹里不显示渠道段。
const String kBuildChannel = String.fromEnvironment('BUILD_CHANNEL');

/// git 短 SHA（任务 P0.1）：release 脚本注入 `--dart-define=BUILD_SHA=<短 SHA>`；
/// 未注入（调试直跑、旧脚本构建）时为空串 → [kBuildTag] 为空。
const String kBuildSha = String.fromEnvironment('BUILD_SHA');

/// 启动日志用的构建指纹：`e2f9c81 release`；两段都缺时为空串（调用方按
/// 「非空才拼进日志」处理，缺指纹的日志保持旧格式可解析）。
String get kBuildTag {
  final List<String> parts = <String>[
    if (kBuildSha.trim().isNotEmpty) kBuildSha.trim(),
    if (kBuildChannel.trim().isNotEmpty) kBuildChannel.trim(),
  ];
  return parts.join(' ');
}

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
