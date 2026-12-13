# TillRoad release 构建（PowerShell）。
# 用法：pwsh scripts/build-release.ps1
# 构建号自动取当前分支的 git commit count；版本名取 pubspec.yaml 的 version: 前半段。
# App 运行时经 package_info_plus 读取版本名 + 构建号，无需手改 app_info.dart。
$ErrorActionPreference = 'Stop'
Set-Location (Join-Path $PSScriptRoot '..')

$BUILD_NUMBER = (git rev-list --count HEAD).Trim()
$VERSION = ((Get-Content pubspec.yaml -Encoding UTF8 | Where-Object { $_ -match '^version:' }) -replace '^version:\s*','' -split '\+')[0]
Write-Output "构建版本：$($VERSION)+$($BUILD_NUMBER)"

flutter clean
if ($LASTEXITCODE -ne 0) { throw 'flutter clean 失败' }
flutter pub get
if ($LASTEXITCODE -ne 0) { throw 'flutter pub get 失败' }
flutter build apk --release --build-number="$BUILD_NUMBER" --dart-define=API_BASE_URL=https://tillroads-production.up.railway.app
if ($LASTEXITCODE -ne 0) { throw 'flutter build apk 失败' }

Write-Output 'APK: build/app/outputs/flutter-apk/app-release.apk'
Write-Output "版本：$($VERSION)+$($BUILD_NUMBER)"
