#!/usr/bin/env bash
# TillRoad release 构建（Git Bash）。
# 用法：bash scripts/build-release.sh
# 构建号自动取当前分支的 git commit count；版本名取 pubspec.yaml 的 version: 前半段。
# App 运行时经 package_info_plus 读取版本名 + 构建号，无需手改 app_info.dart。
set -euo pipefail
cd "$(dirname "$0")/.."

# Windows 上的 Git Bash 里，Flutter SDK 自带的 `bin/flutter` shell 脚本因仓库文件
# 是 CRLF 行尾而报 `$'\r': command not found`；统一走 cmd.exe 调 flutter.bat。
# `flutter` 必须在 PATH 中（Windows 安装默认已配置）。
#
# MSYS 路径转换坑：Git Bash 会把 `cmd.exe /c ...` 里的 `/c` 当成 POSIX 路径，
# 转成 `C:/Program Files/Git/c`，于是弹出交互式 CMD 而非执行命令。
# 解法：写 `//c`，MSYS 会把它还原成 `/c` 再传给 cmd.exe。
# 注意不要再叠加 MSYS_NO_PATHCONV=1 —— 那会让 `//c` 原样透传，cmd.exe 反而不认。
if command -v cmd.exe >/dev/null 2>&1; then
  FLUTTER=(cmd.exe //c flutter)
else
  FLUTTER=(flutter)
fi

BUILD_NUMBER=$(git rev-list --count HEAD)
# 任务 P0.1：构建指纹（与 build-release.ps1 同口径）。核对线上包以短 SHA
# 为准——versionName（pubspec）常落后于实际代码，指纹不会。
BUILD_SHA=$(git rev-parse --short=7 HEAD)
BUILD_CHANNEL=release
VERSION=$(grep '^version:' pubspec.yaml | sed 's/version: //' | cut -d'+' -f1)
echo "构建版本：${VERSION}+${BUILD_NUMBER}（${BUILD_SHA} ${BUILD_CHANNEL}）"

"${FLUTTER[@]}" clean
"${FLUTTER[@]}" pub get
"${FLUTTER[@]}" build apk --release \
  --build-number="${BUILD_NUMBER}" \
  --dart-define=API_BASE_URL=https://tillroads-production.up.railway.app \
  --dart-define=BUILD_SHA=${BUILD_SHA} \
  --dart-define=BUILD_CHANNEL=${BUILD_CHANNEL}
BUILD_EXIT=$?
if [ "${BUILD_EXIT}" -ne 0 ]; then
  echo "flutter build apk 失败（退出码 ${BUILD_EXIT}）" >&2
  exit "${BUILD_EXIT}"
fi

APK_PATH="build/app/outputs/flutter-apk/app-release.apk"
if [ ! -f "${APK_PATH}" ]; then
  echo "APK 未生成：${APK_PATH}" >&2
  exit 1
fi
echo "APK: ${APK_PATH}"
echo "版本：${VERSION}+${BUILD_NUMBER}（${BUILD_SHA} ${BUILD_CHANNEL}）"
