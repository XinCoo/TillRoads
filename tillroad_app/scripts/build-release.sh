#!/usr/bin/env bash
# TillRoad release 构建（Git Bash）。
# 用法：bash scripts/build-release.sh
# 版本口径（阶段6-C C1）：versionName = 2.<yy>.<MMDD>.<letter>，letter 由当日
# 已有产物探测自动递增；versionCode = <yy><MMDD><两位序号>，单调递增可覆盖安装。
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

BUILD_SHA=$(git rev-parse --short=7 HEAD)
BUILD_CHANNEL=release

# ── 阶段6-C C1：版本号当日字母自动递增 ──────────────────────────────────
# 探测口径：扫描当日产物 output-metadata.json 的 elements[].versionName，
# 取当日前缀 `2.<yy>.<MMDD>.` 下的最大字母 +1（当日首次构建 = a）。
# 探测必须在 flutter clean 之前——clean 会删掉 build 目录里的产物 metadata，
# 而每次 build 结束会重新生成它，供下一次构建探测。
YY=$(date +%y)
MMDD=$(date +%m%d)
NAME_PREFIX="2.${YY}.${MMDD}."
META_PATH="build/app/outputs/apk/release/output-metadata.json"
NEXT_INDEX=0
ALPHABET=abcdefghijklmnopqrstuvwxyz
if [ -f "$META_PATH" ]; then
  while IFS= read -r vn; do
    case "$vn" in
      "$NAME_PREFIX"*)
        suffix=${vn#"$NAME_PREFIX"}
        ch=${suffix:0:1}
        case "$ch" in
          [a-z])
            idx=$(( $(printf '%d' "'$ch") - $(printf '%d' "'a") + 1 ))
            if [ "$idx" -gt "$NEXT_INDEX" ]; then NEXT_INDEX=$idx; fi
            ;;
        esac
        ;;
    esac
  done < <(grep -o '"versionName"[[:space:]]*:[[:space:]]*"[^"]*"' "$META_PATH" 2>/dev/null | sed 's/.*"\([^"]*\)"$/\1/' || true)
fi
if [ "$NEXT_INDEX" -gt 25 ]; then
  echo "当日字母已排到 z 之后（探测到序号 $NEXT_INDEX），请检查探测口径" >&2
  exit 1
fi
LETTER=${ALPHABET:$NEXT_INDEX:1}
BUILD_NAME="${NAME_PREFIX}${LETTER}"
SEQ=$(( NEXT_INDEX + 1 ))
BUILD_NUMBER=$(printf '%s%s%02d' "$YY" "$MMDD" "$SEQ")

echo "构建版本：versionName=$BUILD_NAME versionCode=$BUILD_NUMBER git=$BUILD_SHA channel=$BUILD_CHANNEL"

"${FLUTTER[@]}" clean
"${FLUTTER[@]}" pub get
"${FLUTTER[@]}" build apk --release \
  --build-name="${BUILD_NAME}" \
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
echo "最终版本：versionName=$BUILD_NAME versionCode=$BUILD_NUMBER git=$BUILD_SHA channel=$BUILD_CHANNEL"
echo "APK: ${APK_PATH}"
