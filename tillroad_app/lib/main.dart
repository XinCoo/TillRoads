import 'dart:async';
import 'dart:ui' show PlatformDispatcher;

import 'package:flutter/cupertino.dart';
import 'package:flutter/foundation.dart'
    show FlutterError, FlutterErrorDetails, FlutterExceptionHandler;

import 'api/api_client.dart' show ApiClient;
import 'config/api_config.dart';
import 'config/app_info.dart';
import 'config/local_config.dart';
import 'local/first_fill.dart' show ensureInitialData;
import 'local/local_db.dart' show LocalDb;
import 'local/local.dart'
    show
        checkLocalStatusConsistency,
        migratePrivateQuestions,
        PushScheduler;
import 'logging/app_logger.dart';

import 'widgets/app_gate.dart' show AppGate;
import 'storage/app_dirs.dart';
import 'storage/log_migration.dart' show migrateLegacyLogs;
import 'theme/app_theme.dart';
Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  await initializeApiToken();
  // 日志初始化要尽可能早：越早接上，越不容易丢掉启动阶段的异常。
  await AppLogger.instance.init();
  // m32036：先建好 App 私有目录，再迁移旧日志目录。
  //
  // 顺序要紧：`AppDirs.init()` 必须在 `AppLogger.init()` 之后——日志写入器
  // 初始化时就要求目录能写（它在 `open()` 里直接调 `AppDirs.logs()`），
  // 而 `AppDirs` 自带幂等的 create + 探针，所以这里再调一次只是「确保 data/ 也在」。
  //
  // 迁移必须放在**日志初始化之后**：迁移自己要用 `AppLogger` 记录结果；
  // 也必须放在读日志之前，否则首启动那一瞬间读到的还是旧目录。
  // 两步都不阻塞启动失败：失败已经由内部 catch + warn 处理，这里再兜一层，
  // 保证「目录/迁移出问题」永远不会让 App 起不来。
  try {
    await AppDirs.init();
  } catch (e) {
    AppLogger.instance.warn('APP', 'App 私有目录初始化失败，降级运行：$e');
  }
  try {
    await migrateLegacyLogs();
  } catch (e) {
    AppLogger.instance.warn('APP', '旧日志迁移失败，跳过：$e');
  }
  _installErrorHandlers();
  // 本地库初始化（R1）。失败不拖垮启动：降级为「不启用本地优先」并记日志。
  await _initLocalDb();
  // 最小首次填充（R2）：后台跑，不阻塞 runApp（拍板第 3 条）。
  // 本地空时页面显示骨架，填充完成后 `kLocalDataRevision` 通知重读。
  if (kLocalFirstEnabled && !kUseMock) {
    // R4a：启动时补推上次没推完的写操作（网络断过、进程被杀都可能留下队列）。
    // 顺序要紧：先等首次填充跑完，再补推——推送成功后回写的 server_id 不能被
    // 随后全量覆写的父表 deleteSynced 抹掉。两者都不 await，不阻塞首屏。
    // R4b：填充 + 补推完成后再跑一次「本地 vs 云端状态分布」一致性校验，
    // 不一致就自动拉一次全量对账（任务 D3）。
    unawaited(
      ensureInitialData()
          .then((_) async {
        // 任务 F：升级用户把旧版本留在云端的私有题拉进本地（只拉一次；本地
        // 已有私有题时内部会跳过）。必须放在首填之后 —— 首填会写入官方题，
        // 而迁移靠「本地没有私有题」判断要不要跑，顺序反了就永远不会执行。
        await migratePrivateQuestions();
        PushScheduler.pushOnStartup();
        await checkLocalStatusConsistency();
      })
          .catchError((Object e) {
        AppLogger.instance.warn('SYNC', '首次填充失败，跳过启动补推：$e');
      }),
    );
  }
  if (!kUseMock) {
    unawaited(_prewarm());
  }
  final String appVersion = await getAppVersion();
  runApp(const TillRoadApp());
  // 任务 P0.1：日志追加构建指纹（BUILD_SHA 短 SHA + BUILD_CHANNEL 渠道，由
  // build-release.ps1/.sh 经 --dart-define 注入）。核对线上包以短 SHA 为准：
  // versionName（pubspec）常落后于实际代码，指纹不会。
  final String buildTag = kBuildTag;
  AppLogger.instance.info(
    'APP',
    '启动 $kAppName v$appVersion'
    '${buildTag.isEmpty ? '' : '（$buildTag）'}'
    '（API=$kApiBaseUrl，mock=$kUseMock）',
  );
}

/// 初始化本地 SQLite（本地优先架构 R1）。
///
/// 任务书 D2：初始化失败时**不崩溃**——捕获异常、记 `AppLogger.error`，
/// 并把 `kLocalFirstEnabled` 强制置 false（桌面平台没有 sqflite 实现，
/// 这里就是它的降级点）。
///
/// R4b 修正：失败时**不再**把 `kLocalFirstEnabled` 当成「写操作也禁用」的开关。
/// 原来这里一次置 false，会让整个 App（包括写操作）静默退回直连云端——
/// 用户看到「提交成功」，其实请求打到了云端，断网时直接失败且无任何提示。
/// 现在分成两件事：
///   · `kLocalDbReady` —— 本地库能不能用（写操作的判据）；
///   · `kLocalFirstEnabled` —— 要不要走「本地优先」读路径（读路径的判据）。
/// 本地库确实不可用时两个都置 false，并在 [kLocalDbUnavailableReason] 记原因，
/// 供设置页展示，而不是让用户一头雾水。
///
/// 为什么要在这里等一次 `database`：只有真的 open 过，建表脚本才会跑。
/// 若拖到页面里首次使用时才打开，R1 的「启动即建库」验收就没法验证。
Future<void> _initLocalDb() async {
  try {
    await LocalDb.instance.database;
    kLocalDbReady = true;
    kLocalDbUnavailableReason = null;
    AppLogger.instance.info(
      'DB',
      '本地库就绪（$kLocalDbFileName，本地优先=$kLocalFirstEnabled）',
    );
  } catch (e, stack) {
    LocalDb.instance.lastError = e.toString();
    kLocalDbReady = false;
    kLocalFirstEnabled = false;
    kLocalDbUnavailableReason = e.toString();
    AppLogger.instance.error(
      'DB',
      '本地库初始化失败，已降级为直连云端：$e',
      stackTrace: stack.toString(),
    );
  }
}

/// 全局异常捕获（任务 B1）。
///
/// 两条链路必须都接：
///   - `FlutterError.onError`：框架内部的构建/布局/绘制异常（脏 ``Widget``、越界等）；
///   - `PlatformDispatcher.instance.onError`：**异步未捕获异常**（Future 里 `throw` 而
///     没人 `catch`），这类异常不会进入 `FlutterError`，release 包里表现就是「点了没反应」。
///
/// 「保留默认行为」的具体含义：
///   - debug：仍然 `FlutterError.presentError` 打红字，否则开发期看不到；
///   - release：**不**调 presentError（它只写控制台），也绝不弹框——我们的日志已经落盘，
///     用户可一键导出，比红屏有用得多。
void _installErrorHandlers() {
  final FlutterExceptionHandler? original = FlutterError.onError;
  FlutterError.onError = (FlutterErrorDetails details) {
    AppLogger.instance.error(
      'FLUTTER',
      details.exceptionAsString(),
      stackTrace: details.stack?.toString() ??
          details.context?.toString(),
    );
    // debug 下继续走框架默认输出（红屏/控制台），release 下安静记日志。
    original?.call(details);
  };

  PlatformDispatcher.instance.onError = (Object error, StackTrace stack) {
    AppLogger.instance.error(
      'ASYNC',
      error.toString(),
      stackTrace: stack.toString(),
    );
    // 返回 true 表示「已处理」：不会再被引擎当成未捕获异常上抛（release 下会静默）。
    return true;
  };
}

/// 预热后端连接：只发一次轻量请求，结果完全忽略。
///
/// 单独建一个 `ApiClient` 并在用完后立刻 `close()`，
/// 避免这个一次性请求占着页面（如首页）持有的连接池。
Future<void> _prewarm() async {
  final ApiClient client = ApiClient();
  final Stopwatch watch = Stopwatch()..start();
  try {
    await client.get('/health');
    watch.stop();
    debugPrint('[prewarm] GET /health 成功，耗时 ${watch.elapsedMilliseconds}ms');
  } catch (e) {
    watch.stop();
    // 预热失败是正常情况（后端没起 / 离线演示），不打扰用户
    debugPrint('[prewarm] GET /health 失败（${watch.elapsedMilliseconds}ms）：$e');
  } finally {
    client.close();
  }
}

/// 应用根组件
///
/// 刻意不使用 `MaterialApp`：
/// - 产品目标是 iOS 原生手感，Material 的 ripple / shared axis 转场
///   在动效规范（fe-11-audit-motion-spec.md）里明确禁止；
/// - 少一层 Material 依赖，`pubspec` 只留 `cupertino_icons`。
class TillRoadApp extends StatelessWidget {
  const TillRoadApp({super.key});

  @override
  Widget build(BuildContext context) {
    return CupertinoApp(
      title: '题路',
      debugShowCheckedModeBanner: false,
      theme: AppTheme.light(),
      home: const AppGate(),
    );
  }
}

// 门禁（引导页 → Token → 许可）见 widgets/app_gate.dart：AppGate = 引导外层，
// ApiTokenGate = Token + 许可门禁（m53225 C3）。
