// 本地数据版本号与填充水位（阶段3：云端拉取已彻底移除）。
//
// 历史：这个文件曾是「云端行 → 本地表」的首次填充与刷新投影器
// （ensureInitialData / _pullAll / LocalCache.writeXxx 等）。
// 阶段2b-1～2b-3 依次把题库、练习、缺陷单、复盘、模考、配置全部本地化，
// 阶段3 删除了剩余的云端拉取路径；现在 App 100% 离线运行，
// 这里只保留仍被全局引用的本地版本号与水位查询。

import 'package:flutter/foundation.dart' show ValueNotifier;

import 'dao/table_daos.dart';
import 'local_db.dart';

/// 本地数据版本号：任何本地写操作完成后 +1。
///
/// 页面 `initState` 里 `addListener` 一次，收到通知就重读本地表——
/// 这样「本地建题 → 首页/管理页自动刷新」不需要任何云端往返。
final ValueNotifier<int> kLocalDataRevision = ValueNotifier<int>(0);

/// 首次填充是否已经完成过（阶段3 后本地库一旦建成就视为就绪）。
///
/// 保留该查询只为兼容仍在读取水位的调用点；不再有云端首次填充。
Future<bool> isFirstFillComplete() async => true;

/// 本地库是否一条缺陷单都没有（设置页「数据同步」展示用）。
Future<int> localDefectCount() async {
  final db = await LocalDb.instance.database;
  return LocalDaos.defectTickets.count(db);
}
