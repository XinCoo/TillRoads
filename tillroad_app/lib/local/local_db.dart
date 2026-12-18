// 本地 SQLite 数据库的打开/关闭/单例（本地优先架构 R1）。
//
// 职责边界（刻意保持很薄）：
//   · 选数据库文件位置、打开连接、跑建表脚本、暴露 `database` 给 DAO；
//   · **不做**任何业务逻辑、不做同步、不判断平台（平台策略在调用方，见 R2）。
//
// 为什么单例：sqflite 的 `openDatabase` 本身会复用同一个文件句柄，但我们要保证
//   · `main()` 里 await 过一次之后，页面与 DAO 拿到的都是同一个 `Database`；
//   · 测试里能通过 [close] 彻底断开，再验证「重开后数据还在」。
//   用一个显式的单例比依赖 sqflite 的内部缓存更可控。

import 'dart:async';

import 'package:path/path.dart' as p;
import 'package:sqflite/sqflite.dart';

import '../config/local_config.dart';
import '../config/api_config.dart' show kDefaultUserId;
import '../logging/app_logger.dart';
import 'local_schema.dart';

/// 本地库门面。
///
/// 用法：
/// ```dart
/// final Database db = await LocalDb.instance.database;
/// await db.query('defect_tickets');
/// ```
class LocalDb {
  LocalDb._();

  /// 全局唯一实例。
  static final LocalDb instance = LocalDb._();

  Database? _db;

  /// 当前激活的账号库 key（'' = default 库）。由 [switchToUser] 驱动。
  ///
  /// 阶段4：分库隔离。所有 DAO 都走 [database] getter，getter 按这个 key
  /// 打开独立文件；[switchToUser] 只切 key + 关旧连接，下一次 [database]
  /// 调用才懒开新库——这样在没有 sqflite 实现的测试环境里切 key 也不会抛。
  String _activeUserKey = '';

  /// [_db] 当前实际打开的 key。database getter 靠它判断是否需要换库。
  String _openedKey = '';

  /// 正在打开中的 Future：并发调用 [database] 只真正 open 一次。
  Future<Database>? _opening;

  /// 单调递增的库代次：每次 [switchToUser] 自增，用来作废在途 open。
  ///
  /// `openDatabase` 是异步的。A 库 open 还在飞时若切到 B，A 的连接打开完成后
  /// 若仍被写进 `_db` 并盖上「当前 _activeUserKey(B)」的戳，getter 会把 A 的
  /// 连接当成 B 库返回（"过期连接 + 新 key 戳"）。open 前后比对 generation 与
  /// key 快照，不一致就丢弃那条连接并按新状态重开。
  int _generation = 0;

  /// 最近一次初始化失败的原因（供设置页/日志展示；成功时为 null）。
  String? lastError;

  /// 测试专用：覆盖 sqflite 的工厂与数据库路径。
  ///
  /// 生产代码绝不调用它。测试里用 `sqflite_common_ffi` 提供的
  /// `databaseFactoryFfi` + 内存/临时目录路径。
  static DatabaseFactory? debugFactoryOverride;
  static String? debugPathOverride;

  /// 测试专用：覆盖数据库**目录**（分库测试用，指定临时目录）。
  ///
  /// 优先级低于 [debugPathOverride]：后者一旦设置，路径完全固定、忽略
  /// 账号 key（兼容现有全部单库测试）。
  static String? debugDirOverride;

  /// 拿到数据库连接（首次调用时打开并建表）。
  ///
  /// 失败时抛出原始异常——**降级由调用方决定**（`main()` 里 catch 后把
  /// `kLocalFirstEnabled` 置 false，见任务书 D2）。这里不吞异常，否则测试
  /// 无法区分「建表 SQL 写错」与「平台不支持」。
  Future<Database> get database {
    final Database? existing = _db;
    if (existing != null && existing.isOpen && _openedKey == _activeUserKey) {
      return Future<Database>.value(existing);
    }
    return _opening ??= _open().whenComplete(() => _opening = null);
  }

  Future<Database> _open() async {
    // P0 F2：同一份 key 快照同时用于算路径与盖 _openedKey 戳，绝不在 await
    // 之后重读全局 _activeUserKey（那会把旧连接的戳盖成新 key）。
    final String key = _activeUserKey;
    final int generation = _generation;
    final DatabaseFactory factory = debugFactoryOverride ?? databaseFactory;
    final String dir = debugDirOverride ?? await factory.getDatabasesPath();
    final String path =
        debugPathOverride ?? p.join(dir, _fileNameForKey(key));

    final Database db = await factory.openDatabase(
      path,
      options: OpenDatabaseOptions(
        version: kLocalSchemaVersion,
        onConfigure: (Database db) async {
          // 显式打开外键——即使我们**没有**声明任何 FOREIGN KEY（见 local_schema.dart
          // 的说明），保留这一行是为了：将来若要加约束，不必再改这里；
          // 且 sqflite 的默认值在各平台不一致，显式声明行为更可预期。
          await db.execute('PRAGMA foreign_keys = ON');
        },
        onCreate: (Database db, int version) async {
          final Batch batch = db.batch();
          for (final String statement in kLocalSchemaStatements) {
            batch.execute(statement);
          }
          await batch.commit(noResult: true);
        },
        onUpgrade: (Database db, int from, int to) async {
          // ── 阶段2a 全新库口径：低于 v7 的旧库一次性全表删除重建 ──────────
          // 用户已确认不保全任何本地存量数据（当成全新 App）。因此不再做
          // ADD COLUMN 补列 / 幂等增量迁移，也不尝试拉回云端合并：直接 DROP
          // 全部业务表后重跑 kLocalSchemaStatements，一次到位得到 v7 全表。
          // 这只发生在「本次跳变」（from < 7 → to == 7）；v7 之后的版本
          // 恢复常规增量迁移，届时在下面按 `from < 8` 等加分支即可。
          if (from < 7) {
            await _rebuildForFreshStart(db, from, to);
            return;
          }

          // ── 阶段2b-1 归属治理：v7 → v8 一次性清空 questions ─────────────
          // 题库已纯本地化；旧的 questions 行里官方题归属写的是首次填充时
          // settle 前的 kDemoUserId（可能是默认值或上一账号），换账号也从不清，
          // 导致「题库管理混入其他账户题目」。这里只清题目表，科目/考点/
          // 档案/模考/复盘等配置表全部保留（用户已确认放弃存量题库数据）。
          // 只发生在这一个跳变（from < 8）；之后恢复常规增量迁移。
          if (from < 8) {
            await db.delete('questions');
            AppLogger.instance.info('LOCAL', '题库一次性清空（归属治理）');
          }

          // v1 → v2：defect_tickets 新增 custom_reason 列（C3 自定义错因）。
          //
          // 刻意**不**重建表：本地库里有尚未推送的写操作，重建会把队列丢掉。
          // 加列是幂等的（IF NOT EXISTS 语义），重复执行也安全。
          if (from < 2) {
            // 先查列是否已存在：ALTER TABLE ADD COLUMN 不幂等，
            // 重复执行会报「duplicate column name」。
            final List<Map<String, Object?>> cols = await db.rawQuery(
              "PRAGMA table_info(defect_tickets)",
            );
            final bool hasCustomReason = cols.any(
              (Map<String, Object?> c) => c['name'] == 'custom_reason',
            );
            if (!hasCustomReason) {
              await db.execute(
                'ALTER TABLE defect_tickets ADD COLUMN custom_reason TEXT',
              );
            }
          }
          // v2 → v3：新增 T7 `questions`（本地题库，任务书 A1）。
          //
          // 全部语句都是 `CREATE TABLE/INDEX IF NOT EXISTS`，天然幂等；
          // 但**只建表不加列**——v3 是一次「纯增量」，不动老表，
          // 所以不需要像 v2 那样先 PRAGMA 探查。老用户升级后题库为空，
          // 由首次导入/云端拉取填充。
          if (from < 3) {
            for (final String statement in kLocalQuestionsSchemaStatements) {
              await db.execute(statement);
            }
          }

          // v3 → v4：新增本地模考三表（任务书 D1）。
          // 同样是纯增量，不复用也不改写 T8 `mock_exams`（那是云端卷的投影，
          // 主键是 server_id；本地卷没有 server_id，见 local_schema.dart）。
          if (from < 4) {
            for (final String statement in kLocalMockSchemaStatements) {
              await db.execute(statement);
            }
          }

          // v4 → v5：第二轮缺陷单本地化。defect_tickets 新增 5 列
          // （question_local_id + 4 个题面快照列）与 1 个反查索引。
          // 同样用 PRAGMA 探查列是否已经存在——ALTER TABLE ADD COLUMN 不幂等，
          // 老用户升级/测试重复跑迁移时不能报 duplicate column name。
          if (from < 5) {
            final List<Map<String, Object?>> cols = await db.rawQuery(
              "PRAGMA table_info(defect_tickets)",
            );
            final Set<String> existing = cols
                .map((Map<String, Object?> c) => c['name']! as String)
                .toSet();
            const List<String> newColumns = <String>[
              'question_local_id',
              'stem_snapshot',
              'options_snapshot',
              'answer_snapshot',
              'question_type_snapshot',
            ];
            for (final String column in newColumns) {
              if (!existing.contains(column)) {
                await db.execute(
                  'ALTER TABLE defect_tickets ADD COLUMN $column TEXT',
                );
              }
            }
            await db.execute(
              'CREATE INDEX IF NOT EXISTS idx_dt_question_local '
              'ON defect_tickets(question_local_id)',
            );
          }

          // v5 → v6：新增 defect_questions 多对多关联表（第二轮补漏）。
          // 纯增量、全部 CREATE ... IF NOT EXISTS，重复执行安全。
          if (from < 6) {
            for (final String statement
                in kLocalDefectQuestionsSchemaStatements) {
              await db.execute(statement);
            }
          }

          // v8 → v9（阶段5 判分引擎）：questions.answer_spec / attempts.grade_meta。
          // 纯加列、可空 TEXT，历史行安全；严禁 DROP / DELETE / rebuild。
          // 用 PRAGMA 探查保证幂等（升级只发生一次，但测试可能重复跑迁移）。
          if (from < 9) {
            final List<Map<String, Object?>> qCols =
                await db.rawQuery("PRAGMA table_info(questions)");
            if (!qCols.any((Map<String, Object?> c) =>
                c['name'] == 'answer_spec')) {
              await db.execute(
                'ALTER TABLE questions ADD COLUMN answer_spec TEXT',
              );
            }
            final List<Map<String, Object?>> aCols =
                await db.rawQuery("PRAGMA table_info(attempts)");
            if (!aCols.any((Map<String, Object?> c) =>
                c['name'] == 'grade_meta')) {
              await db.execute(
                'ALTER TABLE attempts ADD COLUMN grade_meta TEXT',
              );
            }
            AppLogger.instance.info(
              'LOCAL',
              '判分列升级 v$from→v$to（answer_spec / grade_meta，仅加列）',
            );
          }

          assert(from < to, 'onUpgrade 只在版本上升时触发');
        },
      ),
    );

    // P0 F2：在途切换检测。open 期间若 key 或代次变了，这条连接是按旧 key
    // 打开的，必须丢弃（关掉且**不写入 _db**），再按当前状态重开。
    if (generation != _generation || key != _activeUserKey) {
      if (db.isOpen) {
        try {
          await db.close();
        } catch (e) {
          AppLogger.instance.warn('DB', '丢弃过期账号库连接失败：$e');
        }
      }
      return _open();
    }

    _db = db;
    _openedKey = key;
    lastError = null;
    return db;
  }

  /// 把 user id 规范成分库文件名后缀。
  ///
  /// 空 id 或默认演示 id → ''（落到 default 库 tillroad_local.db）；
  /// 其余取前 8 位（与导出文件名同口径，避免超长文件名）。
  static String userKey(String userId) {
    final String trimmed = userId.trim();
    if (trimmed.isEmpty || trimmed == kDefaultUserId) return '';
    return trimmed.length <= 8 ? trimmed : trimmed.substring(0, 8);
  }

  static String _fileNameForKey(String key) =>
      key.isEmpty ? kLocalDbFileName : 'tillroad_local_$key.db';

  /// 当前激活的账号库 key（只读，供诊断/测试断言）。
  String get activeUserKey => _activeUserKey;

  /// 切换到 [userId] 对应的账号库。
  ///
  /// 身份结算成功后调用：只更新 key + 关闭旧连接，新库在下次 [database]
  /// 调用时懒开。切回同一账号时若库已打开则 no-op。旧账号的库文件**保留**
  /// 不删（切回来数据还在），这是「物理隔离 + 切回恢复」的基础。
  Future<void> switchToUser(String userId) async {
    final String key = userKey(userId);
    if (key == _activeUserKey &&
        _db != null &&
        _db!.isOpen &&
        _openedKey == key) {
      return;
    }
    // P0 F2：推进代次，作废任何在途 open——它完成后会因 generation 不符丢弃连接。
    _generation++;
    _activeUserKey = key;
    final Database? old = _db;
    _db = null;
    _opening = null;
    _openedKey = '';
    if (old != null && old.isOpen) {
      try {
        await old.close();
      } catch (e) {
        AppLogger.instance.warn('DB', '关闭旧账号库失败：$e');
      }
    }
    AppLogger.instance.info('DB', '账号库切换 → ${_fileNameForKey(key)}');
  }

  /// P0 F3：切库前拒绝空 key 的包装——`userKey(userId)` 为空（空 id 或默认演示
  /// id）时**跳过切换、保留当前真实库**，绝不因空 key 回落到 default 空库。
  ///
  /// 身份结算（/me 缺 id / 返回默认演示 id）、冷启动恢复、退出登录等路径都走
  /// 这里，避免一次空 id 结算把用户正在看的真实库切成空库（"数据消失"）。
  /// [switchToUser] 本身仍接受 ''——测试重置到 default 库要用到。
  Future<void> switchToUserIfIdentified(String userId) async {
    if (userKey(userId).isEmpty) return;
    await switchToUser(userId);
  }

  /// 关闭连接（测试与「重建本地库」用）。
  ///
  /// 生产路径里不需要主动调用：进程结束时 sqflite 会自动落盘。
  Future<void> close() async {
    final Database? db = _db;
    _db = null;
    _opening = null;
    _openedKey = '';
    if (db != null && db.isOpen) await db.close();
  }

  /// 全新口径的一次性重建：DROP 所有非 sqlite_ 内部表后重跑全量建表脚本。
  ///
  /// 只在 onUpgrade 的 `from < 7` 分支调用一次；用户已确认放弃存量数据，
  /// 所以不做任何拉回/合并/幂等补列。DROP 与建表各走一个 Batch，
  /// 避免中途失败留下「部分表被删」的半截库。
  Future<void> _rebuildForFreshStart(Database db, int from, int to) async {
    final List<Map<String, Object?>> tables = await db.rawQuery(
      "SELECT name FROM sqlite_master WHERE type = 'table' "
      "AND name NOT LIKE 'sqlite_%'",
    );
    final Batch drop = db.batch();
    for (final Map<String, Object?> row in tables) {
      drop.execute('DROP TABLE IF EXISTS "${row['name']}"');
    }
    await drop.commit(noResult: true);

    final Batch create = db.batch();
    for (final String statement in kLocalSchemaStatements) {
      create.execute(statement);
    }
    await create.commit(noResult: true);

    AppLogger.instance.info('LOCAL', '本地库重建 v$from→v$to（全新口径）');
  }

  /// 当前是否已打开（不触发打开）。
  bool get isOpen => _db?.isOpen ?? false;

  /// 自检：返回实际存在的表名与索引名。
  ///
  /// 供单元测试与设置页的「数据同步」分区使用（R2 起会显示在诊断里）。
  Future<LocalDbInventory> inspect() async {
    final Database db = await database;
    final List<Map<String, Object?>> tables = await db.rawQuery(
      "SELECT name FROM sqlite_master WHERE type = 'table' AND name NOT LIKE 'sqlite_%' ORDER BY name",
    );
    final List<Map<String, Object?>> indexes = await db.rawQuery(
      "SELECT name FROM sqlite_master WHERE type = 'index' AND name NOT LIKE 'sqlite_%' ORDER BY name",
    );
    return LocalDbInventory(
      tables: tables
          .map((Map<String, Object?> r) => r['name']! as String)
          .toList(growable: false),
      indexes: indexes
          .map((Map<String, Object?> r) => r['name']! as String)
          .toList(growable: false),
    );
  }
}

/// [LocalDb.inspect] 的返回值。
class LocalDbInventory {
  const LocalDbInventory({required this.tables, required this.indexes});

  final List<String> tables;
  final List<String> indexes;

  /// 缺失的表（期望 [kLocalTableNames] 全覆盖）。
  List<String> get missingTables => kLocalTableNames
      .where((String t) => !tables.contains(t))
      .toList(growable: false);

  /// 缺失的索引（期望 [kLocalIndexNames] 全覆盖）。
  List<String> get missingIndexes => kLocalIndexNames
      .where((String i) => !indexes.contains(i))
      .toList(growable: false);

  @override
  String toString() =>
      'LocalDbInventory(tables=${tables.length}, indexes=${indexes.length}, '
      'missingTables=$missingTables, missingIndexes=$missingIndexes)';
}
