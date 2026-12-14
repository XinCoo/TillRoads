// 底部三个 Tab 的容器：首页 / 缺陷单 / 我的（原在 main.dart，m53225 拆出）。
//
// 为什么要拆：m53225 的许可门禁（widgets/app_gate.dart）需要 import RootTabs，
// 而 main.dart 是入口、不适合被反向 import；把 RootTabs 挪到独立文件避免循环。
import 'package:flutter/cupertino.dart';

import '../local/local.dart' show PushScheduler, kLocalDataRevision;
import '../logging/nav_observer.dart' show LoggingNavigatorObserver;
import '../pages/defects_page.dart';
import '../pages/home_page.dart';
import '../pages/profile_page.dart';
import '../theme/app_theme.dart';
/// 底部三个 Tab 的容器（首页 / 缺陷单 / 我的）
///
/// FE-UI 重构：原来是五个 Tab（首页 / 缺陷单 / 验证 / 模考 / 复盘）。
/// 收敛成三个后，「验证 / 模考 / 复盘」不再是并列分区，而是从「我的」页
/// 或首页快捷入口按需 push 的**二级页**（文件均保留，未删）。
/// 而不是 Material 的 `BottomNavigationBar`：前者是 iOS 原生的
/// 标签栏行为（无 ripple、图标与文字垂直居中、选中态用主色而非高亮块）。
///
/// FE-07 改为 `StatefulWidget` + `CupertinoTabController`：
/// 首页的「转缺陷单」快捷入口需要以代码切 Tab，而 `CupertinoTabScaffold`
/// 只有拿到 controller 才能被外部改选中项。
class RootTabs extends StatefulWidget {
  const RootTabs({super.key});

  @override
  State<RootTabs> createState() => _RootTabsState();
}

class _RootTabsState extends State<RootTabs> with WidgetsBindingObserver {
  final CupertinoTabController _controller = CupertinoTabController();

  @override
  void initState() {
    super.initState();
    // R4a：回前台时补推（任务 C2）。用生命周期观察者而不是 connectivity_plus，
    // 因为硬约束禁止新依赖，而「从后台切回来」正是用户联网后最常见的时刻。
    WidgetsBinding.instance.addObserver(this);
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) {
      PushScheduler.schedule();
      kLocalDataRevision.value++;
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _controller.dispose();
    super.dispose();
  }

  /// 供首页快捷入口调用（目前只有「转缺陷单」用，切到索引 1）。
  ///
  /// 直接改 `_controller.index`：
  ///   · 不用 `animateTo` —— `CupertinoTabController` 只有 `index` setter，
  ///     `TabController.animateTo` 是 Material 的 API，这里没有；
  ///   · 上界跟着 Tab 数量走（现为 3），写死 4 会在缩减 Tab 后悄悄失效。
  void _switchTab(int index) {
    if (index < 0 || index > 2) return;
    _controller.index = index;
  }

  @override
  Widget build(BuildContext context) {
    return CupertinoTabScaffold(
      controller: _controller,
      tabBar: CupertinoTabBar(
        backgroundColor: AppColors.card,
        activeColor: AppColors.accent,
        inactiveColor: AppColors.secondaryLabel,
        // iOS 标签栏顶部分割线，0.5px 物理像素
        border: const Border(
          top: BorderSide(color: AppColors.separator, width: 0.5),
        ),
        items: const <BottomNavigationBarItem>[
          BottomNavigationBarItem(icon: Icon(CupertinoIcons.home), label: '首页'),
          BottomNavigationBarItem(
            icon: Icon(CupertinoIcons.doc_text),
            label: '缺陷单',
          ),
          BottomNavigationBarItem(
            icon: Icon(CupertinoIcons.person),
            label: '我的',
          ),
        ],
      ),
      tabBuilder: (BuildContext context, int index) {
        // 每个 Tab 一个独立的 CupertinoTabView（各自持有 Navigator），
        // 这样切换 Tab 不会丢失各页的滚动位置与导航栈。
        return CupertinoTabView(
          // 每个 Tab 的 Navigator 都挂一个观察者：底部切 Tab 不会重建 Navigator，
          // 但 push 详情页大多发生在单个 Tab 栈内，挂在这里就能覆盖。
          navigatorObservers: <NavigatorObserver>[
            LoggingNavigatorObserver(),
          ],
          builder: (BuildContext context) {
            switch (index) {
              case 0:
                return HomePage(onSwitchTab: _switchTab);
              case 1:
                return const DefectsPage();
              case 2:
                return const ProfilePage();
              default:
                return HomePage(onSwitchTab: _switchTab);
            }
          },
        );
      },
    );
  }
}
