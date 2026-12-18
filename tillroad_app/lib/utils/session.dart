// 会话（Token）切换与「换账号后清本机残留」的共享实现（A3③）。
//
// ── 为什么放在 utils 而不是 ui 层 ─────────────────────────────────────────
// 「我的」页（profile_page.dart）与「设置」页（settings_page.dart）各有一个
// 「切换 Token」入口。两边必须**行为完全一致**：同样的校验、同样的清理、
// 同样的报错文案。把核心逻辑抽到这里，两个页面只负责「弹输入框」与
// 「把结果渲染成提示」。
//
// ── 切换顺序（关键：先验证，后写盘）────────────────────────────────────
//  1. 用**新 token** 直连 `GET /me` 校验它是否真的可用；
//     · 失败 → 直接抛错，**一个字节都没写盘**，旧 token 继续有效；
//  2. 校验通过 → 才 `saveApiToken(token)` 落盘；
//  3. 只有真的换了账号，才清上一个账号的会话态残留（prefs / pending / meta /
//     日志 / 缓存）；分库后业务表按账号物理隔离，绝不再清业务表；
//  4. 最后把新用户的 id 记到 `current_user_id`，供「我的」页展示真实 id。
//
// 任务 P0.4：第 3 步是否连带清许可缓存，改由「是否真的换了账号」决定——
// 比较 `profile.id` 与切换前的 `kDemoUserId`。同一 token 重存（id 相同）
// 时保留许可缓存：设备没变、账号没变，清掉只会把 5 天验证窗口打回零，
// 让门禁白白多走一次 POST /auth/verify。换账号时照旧清（m53225 C3：
// 上一个账号的许可有效期 / 验证时间不能带给新账号）。
//
// 为什么必须先验证：`ApiClient` 的 Authorization 头取自全局 `kApiToken`，
// 没有单请求级 token 覆盖能力（api_client.dart 不在本次改动范围内）。
// 若先写盘再校验，一旦新 token 无效，旧 token 已经被覆盖掉了 ——
// 用户会直接掉线。所以这里用 `UserApi.fetchMeWithToken`（内部直接用
// `package:http` 带 `Authorization: Bearer <新 token>`）做预检，
// **失败不需要回滚**：因为压根没写过盘。

import 'dart:io' show Directory, FileSystemEntity, Platform;

import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite/sqflite.dart' show DatabaseExecutor;
import 'package:http/http.dart' as http;

import '../api/api_client.dart' show ApiException;
import '../api/user_api.dart';
import '../config/api_config.dart';
import '../local/local.dart';
import '../logging/app_logger.dart';
import '../storage/app_dirs.dart';
import '../config/device_info.dart' show kDeviceIdPrefsKey;
import 'license_cache.dart'
    show clearLicenseCache, kLastVerifiedAtPrefsKey, kLicenseExpiresAtPrefsKey;

/// Token 在 shared_preferences 里的键名（与 api_config.dart 一致）。
const String kApiTokenPrefsKey = 'api_token';

/// 切换 Token 的结果。
class SwitchTokenResult {
  const SwitchTokenResult({
    required this.profile,
    required this.removedFiles,
    required this.removedPrefs,
  });

  /// 新 token 对应的用户资料（来自 `GET /me`）。
  final UserProfile profile;

  /// 清理掉的本机缓存文件数。
  final int removedFiles;

  /// 清理掉的 shared_preferences 键数（不含 api_token / current_user_id）。
  final int removedPrefs;

  /// 展示用名字（后端 display_name）。
  String get displayName => profile.displayName;
}

/// 切换到新 token：校验 → 落盘 → 清旧账号残留 → 记新用户 id。
///
/// 失败时抛异常（通常是 [ApiException]）且**不写盘**，旧 token 保持有效。
Future<SwitchTokenResult> switchApiToken(
  String token, {
  http.Client? httpClient,
}) async {
  final String normalized = token.trim();
  if (normalized.isEmpty) {
    throw ApiException('Token 不能为空');
  }

  // ① 先校验：新 token 必须真的能取到用户，否则一切都不动。
  final UserProfile profile = await UserApi.fetchMeWithToken(
    normalized,
    httpClient: httpClient,
  );

  // ② 校验通过才写盘。
  await saveApiToken(normalized);

  // 任务 P0.4：是否换了账号，以「新 profile.id ≠ 上一个 current_user_id」为准。
  // /me 成功但没带 id（极端后端异常）时按「没换」处理——凭证没变，许可缓存
  // 仍然可信；persistCurrentUserId 对空 id 不写盘，行为自洽。
  final String previousUserId = kDemoUserId.trim();
  final bool accountChanged =
      profile.id.trim().isNotEmpty && profile.id.trim() != previousUserId;

  // ③ 只有真的换了账号，才清上一个账号的会话态残留（prefs / pending / meta /
  //    日志 / 缓存）。同一 token 重存（profile.id 与上一个 current_user_id 相同）
  //    一个键都不动——这是"反复输 token 导致真实库被清"的根因修复：此前无条件
  //    调用 clearSessionLocalState()，其中 LocalDaos.all 的 deleteAll 会清空
  //    8 张业务表。分库后业务表按账号物理隔离，clearSessionLocalState 已不再
  //    遍历 LocalDaos.all；业务数据的清除只保留设置页显式「清除数据」入口。
  int removedFiles = 0;
  int removedPrefs = 0;
  if (accountChanged) {
    removedFiles = await clearSessionLocalState();
    removedPrefs = await _removeOtherPreferences();
    // m53225 C3：上一个账号的许可有效期 / 验证时间不能带给新账号。
    await clearLicenseCache();
  }
  // ④ 记下新用户 id：「我的」页要显示真实 id（而不是硬编码的演示 id）。
  // P0.5 空 id 防护：/me 缺 id 时 UserProfile.fromJson 兜底空串，这里写盘前
  // 显式判空——绝不把 kDemoUserId 写成空串（会让按 user_id 的查询全空）。
  final String newUserId = profile.id.trim();
  // A1（阶段6）：身份落定后的统一收尾——persist + 切库 + revision++/账号代次++。
  // 原先 clearSessionLocalState 里的早期 revision++ 已移除：它发生在写 id / 切库
  // 之前，监听方会先读到旧库数据（切回 002 列表空的竞态根因）。
  await applyCurrentUser(newUserId);
  return SwitchTokenResult(
    profile: profile,
    removedFiles: removedFiles,
    removedPrefs: removedPrefs,
  );
}

/// 清掉「属于上一个账号」的会话态残留（P0 修复后**不再清业务表**）。
///
/// 分库后每个账号一个独立 SQLite 文件，切账号只切 key、旧库文件保留，
/// 因此这里**绝不**遍历 [LocalDaos.all] 做 deleteAll——那正是"反复输 token
/// 导致真实库被清"的根因。业务数据的清除只保留设置页显式「清除数据」入口。
///
/// 仅清确属会话态的部分：
///   · `pending_operations`（待推送队列）+ `local_meta`（同步水位）；
///   · 落盘日志：[AppLogger.instance.clearAll()]；
///   · 导出 / 缓存文件：[purgeCacheDirectories()]。
///
/// 只在真的换了账号时由 [switchApiToken] 调用。返回删除的文件数。
Future<int> clearSessionLocalState() async {
  int removedFiles = 0;
  try {
    final DatabaseExecutor db = await LocalDb.instance.database;
    await LocalDaos.pending.deleteAll(db);
    await LocalDaos.meta.deleteAll(db);
    // A1（阶段6）：revision++ 上移到 applyCurrentUser，等写 id / 切库全部完成后
    // 再统一通知；这里不再 ++（设置页「清除数据」不走本函数，不受影响）。
  } catch (e) {
    AppLogger.instance.warn('SESSION', '清空会话态数据失败：$e');
  }

  try {
    await AppLogger.instance.clearAll();
  } catch (e) {
    AppLogger.instance.warn('SESSION', '清空日志失败：$e');
  }

  removedFiles += await purgeCacheDirectories();
  return removedFiles;
}

/// 删掉缓存目录里的文件（旧 systemTemp/tillroad 与新 AppDirs 根目录）。
///
/// 与设置页原本的 `_purgeCacheDirectories()` 同源，抽到这里给两边共用。
/// 返回删除的文件数；单个文件删除失败只记日志，不中断整体清理。
///
/// m32036：日志/数据目录从 `systemTemp/tillroad` 搬到 `AppDirs` 的
/// `.../TillRoad/{logs,data}` 后，这里必须**两个位置都扫**：
///   · 旧位置是升级前的残留（迁移只搬 `app-*.log`，别的杂物还在）；
///   · 新位置是现在的真目录，不扫就等于「清除本地缓存」对新版本无效。
/// 两处都扫且都不因单个失败中断。
Future<int> purgeCacheDirectories() async {
  int removed = 0;
  final String sep = Platform.pathSeparator;

  // 旧位置：升级前的残留。
  final Directory legacyRoot = Directory(
    '${Directory.systemTemp.path}${sep}tillroad',
  );
  removed += await _purgeDirectory(legacyRoot);

  // 新位置：AppDirs 根目录（含 logs/ 与 data/ 两个子目录）。
  // `AppDirs.root()` 只报告存在的目录、不创建 —— 删东西不需要能写，
  // 而且不该因为「用户点了清缓存」反而把空目录建出来。
  final Directory? appRoot = await AppDirs.root();
  if (appRoot != null) {
    removed += await _purgeDirectory(appRoot);
  }
  return removed;
}

/// 递归删除 [dir] 下所有条目（保留 [dir] 本身，下次启动还能直接写入）。
///
/// 为什么保留根目录：日志写入器一旦初始化就绑定了路径，把目录本身删掉会让
/// 下一次 `append` 报错；留着空目录是无害的。
Future<int> _purgeDirectory(Directory dir) async {
  if (!dir.existsSync()) return 0;
  int removed = 0;
  try {
    await for (final FileSystemEntity entity in dir.list(recursive: true)) {
      try {
        await entity.delete(recursive: true);
        removed++;
      } catch (e) {
        AppLogger.instance.warn('SESSION', '缓存文件删除失败：${entity.path} · $e');
      }
    }
  } catch (e) {
    AppLogger.instance.warn('SESSION', '缓存目录遍历失败：${dir.path} · $e');
  }
  return removed;
}

/// 清掉 shared_preferences 里除 Token 之外的键。
///
/// 保留：`api_token`（当前凭证）、`current_user_id`（当前用户 id，
/// 由 `setCurrentUserId` 随后重写）、`device_id`（设备身份）。
///
/// 任务 P0.4：[keepLicenseCache] 为 true 时连许可缓存（license_expires_at /
/// last_verified_at）一起保留——同一账号重存 token，5 天验证窗口不作废；
/// 默认 false（换账号），许可缓存被清，新账号下次启动强制走一次自己的
/// POST /auth/verify。返回删除的键数。
///
/// P0 F4：本机改名键按账号隔离（`local_nickname_<userKey>`），无论是否换账号
/// 都必须保留——切回旧账号时还能看到当时改的名字。
Future<int> _removeOtherPreferences({bool keepLicenseCache = false}) async {
  final SharedPreferences prefs = await SharedPreferences.getInstance();
  final List<String> keys = prefs
      .getKeys()
      .where(
        (String key) =>
            key != kApiTokenPrefsKey &&
            key != kCurrentUserIdPrefsKey &&
            // m53225 C3：device_id 是「这台设备」的身份（同一物理设备换账号
            // 仍是同一台），永远保留；license_expires_at / last_verified_at
            // 仅在「没换账号」时保留（keepLicenseCache），换账号时由
            // switchApiToken 末尾的 clearLicenseCache() 显式清掉。
            key != kDeviceIdPrefsKey &&
            // P0 F4：本机改名按账号隔离，任何账号的改名结果都不清。
            !key.startsWith('local_nickname_') &&
            !(keepLicenseCache &&
                (key == kLicenseExpiresAtPrefsKey ||
                    key == kLastVerifiedAtPrefsKey)),
      )
      .toList();
  for (final String key in keys) {
    await prefs.remove(key);
  }
  return keys.length;
}
