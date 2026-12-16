# TillRoad release 构建（PowerShell）。
# 用法：pwsh scripts/build-release.ps1
# 构建号自动取当前分支的 git commit count；版本名取 pubspec.yaml 的 version: 前半段。
# App 运行时经 package_info_plus 读取版本名 + 构建号，无需手改 app_info.dart。
$ErrorActionPreference = 'Stop'
Set-Location (Join-Path $PSScriptRoot '..')

$BUILD_NUMBER = (git rev-list --count HEAD).Trim()
# 任务 P0.1：构建指纹。版本名（pubspec `version:` 前半段）常落后于实际代码，
# 核对线上包以短 SHA 为准——启动日志里的 `（<短 SHA> release）` 就来自这两个
# dart-define。注意：build-number 取 git commit count，导库/换基线会把计数
# 清零重算（这正是「versionCode 从 70 变回 1」的根因）；脚本不改口径，但
# 指纹里的短 SHA 不受影响。
$BUILD_SHA = (git rev-parse --short=7 HEAD).Trim()
$BUILD_CHANNEL = 'release'
$VERSION = ((Get-Content pubspec.yaml -Encoding UTF8 | Where-Object { $_ -match '^version:' }) -replace '^version:\s*','' -split '\+')[0]
Write-Output "构建版本：$($VERSION)+$($BUILD_NUMBER)（$BUILD_SHA $BUILD_CHANNEL）"

flutter clean
if ($LASTEXITCODE -ne 0) { throw 'flutter clean 失败' }
flutter pub get
if ($LASTEXITCODE -ne 0) { throw 'flutter pub get 失败' }
flutter build apk --release `
  --build-number="$BUILD_NUMBER" `
  --dart-define=API_BASE_URL=https://tillroads-production.up.railway.app `
  --dart-define=BUILD_SHA=$BUILD_SHA `
  --dart-define=BUILD_CHANNEL=$BUILD_CHANNEL
if ($LASTEXITCODE -ne 0) { throw 'flutter build apk 失败' }

Write-Output 'APK: build/app/outputs/flutter-apk/app-release.apk'
Write-Output "版本：$($VERSION)+$($BUILD_NUMBER)（$BUILD_SHA $BUILD_CHANNEL）"
