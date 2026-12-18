# TillRoad release 构建（PowerShell）。
# 用法：powershell -ExecutionPolicy Bypass -File scripts\build-release.ps1
# 或：  pwsh scripts/build-release.ps1
# 本文件必须是「UTF-8 with BOM」：Windows PowerShell 5.1 在无 BOM 时按系统
# ANSI 码页解码，中文注释会乱码（pwsh 7 默认 UTF-8 不受影响）。
# 版本口径（阶段6-C C1）：versionName = 2.<yy>.<MMDD>.<letter>，letter 由当日
# 已有产物探测自动递增；versionCode = <yy><MMDD><两位序号>，单调递增可覆盖安装。
# App 运行时经 package_info_plus 读取版本名 + 构建号，无需手改 app_info.dart。
$ErrorActionPreference = 'Stop'
Set-Location (Join-Path $PSScriptRoot '..')

# 任务 P0.1：构建指纹。versionName 常落后于实际代码，核对线上包以短 SHA 为准
# ——启动日志里的 `（<短 SHA> release）` 来自下面的 dart-define。
$BUILD_SHA = (git rev-parse --short=7 HEAD).Trim()
if ([string]::IsNullOrWhiteSpace($BUILD_SHA)) {
  throw 'git rev-parse 取到的 BUILD_SHA 为空（git 不在 PATH 或不在 git 仓库中）'
}
$BUILD_CHANNEL = 'release'

# ── 阶段6-C C1：版本号当日字母自动递增 ──────────────────────────────────
# 探测口径：扫描当日产物 output-metadata.json 的 elements[].versionName，
# 取当日前缀 `2.<yy>.<MMDD>.` 下的最大字母 +1（当日首次构建 = a）。
# 探测必须在 flutter clean 之前——clean 会删掉 build 目录里的产物 metadata，
# 而每次 build 结束会重新生成它，供下一次构建探测。
$NOW = Get-Date
$YY = $NOW.ToString('yy')                  # 年份后两位，如 26
$MMDD = $NOW.ToString('MMdd')               # 月日，如 1218
$NAME_PREFIX = "2.$YY.$MMDD."
$META_PATH = 'build/app/outputs/apk/release/output-metadata.json'
$NEXT_INDEX = 0                             # 0 → 'a'
if (Test-Path $META_PATH) {
  try {
    $META = Get-Content $META_PATH -Raw -Encoding UTF8 | ConvertFrom-Json
    foreach ($el in @($META.elements)) {
      $vn = [string]$el.versionName
      if (-not $vn.StartsWith($NAME_PREFIX)) { continue }
      $suffix = $vn.Substring($NAME_PREFIX.Length)
      if ($suffix.Length -lt 1) { continue }
      $ch = [int][char]$suffix[0]
      if ($ch -ge [int][char]'a' -and $ch -le [int][char]'z') {
        $idx = $ch - [int][char]'a' + 1      # a→1, b→2 ...
        if ($idx -gt $NEXT_INDEX) { $NEXT_INDEX = $idx }
      }
    }
  } catch {
    Write-Output "探测当日产物版本失败（按当日首次 a 处理）：$($_.Exception.Message)"
  }
}
if ($NEXT_INDEX -gt 25) {
  throw "当日字母已排到 z 之后（探测到序号 $NEXT_INDEX），请检查探测口径"
}
$LETTER = [char]([int][char]'a' + $NEXT_INDEX)
$BUILD_NAME = "$NAME_PREFIX$LETTER"
$SEQ = $NEXT_INDEX + 1                      # a→01, b→02 ...
$BUILD_NUMBER = "{0}{1}{2:D2}" -f $YY, $MMDD, $SEQ

Write-Output "构建版本：versionName=$BUILD_NAME versionCode=$BUILD_NUMBER git=$BUILD_SHA channel=$BUILD_CHANNEL"

# 用 `&` 调用运算符显式执行外部命令，避免被当成字符串写进输出。
& flutter clean
if ($LASTEXITCODE -ne 0) { throw 'flutter clean 失败' }
& flutter pub get
if ($LASTEXITCODE -ne 0) { throw 'flutter pub get 失败' }
& flutter build apk --release `
  --build-name="$BUILD_NAME" `
  --build-number="$BUILD_NUMBER" `
  --dart-define=API_BASE_URL=https://tillroads-production.up.railway.app `
  --dart-define=BUILD_SHA=$BUILD_SHA `
  --dart-define=BUILD_CHANNEL=$BUILD_CHANNEL
if ($LASTEXITCODE -ne 0) { throw 'flutter build apk 失败' }

$APK_PATH = 'build/app/outputs/flutter-apk/app-release.apk'
if (-not (Test-Path $APK_PATH)) { throw "APK 未生成：$APK_PATH" }
Write-Output "最终版本：versionName=$BUILD_NAME versionCode=$BUILD_NUMBER git=$BUILD_SHA channel=$BUILD_CHANNEL"
Write-Output "APK: $APK_PATH"
