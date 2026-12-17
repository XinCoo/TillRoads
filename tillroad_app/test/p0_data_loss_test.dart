// P0 修复回归（m71781）：改名后数据消失 + 反复输 token 导致真实库被清。
//
// 六条硬约束逐条对应用例：
//   T1 同一账号连续 switchApiToken 三次 → 业务表行数不变（F1 止血：不再清业务表）
//   T2 账号 A 写数据 → 切 B → 切回 A → 数据完整（分库隔离）
//   T3 改名（revision++ + 写 local_nickname_<userKey>）前后库/行数不变（F2/F3）
//   T4 open 在途时 switchToUser → 最终连到新 key 的库（F2 generation 作废在途 open）
//   T5 空 id 调 switchToUserIfIdentified → 不切库、保持原库（F3）
//   T6 改名后重输同账号 token → 昵称仍是本地改名值（F4 + F1）
//
// 全部走 FFI 真 SQLite + MockClient，不依赖 adb / 网络。

import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:tillroad_app/config/api_config.dart'
    show kDefaultUserId, kDemoUserId, setCurrentUserId;
import 'package:tillroad_app/local/local.dart' show LocalDb, kLocalDataRevision;
import 'package:tillroad_app/local/local_schema.dart' show kLocalTableNames;
import 'package:tillroad_app/local/write_queue.dart' show newLocalId;
import 'package:tillroad_app/utils/session.dart' show switchApiToken;

void main() {
  setUpAll(() {
    sqfliteFfiInit();
    LocalDb.debugFactoryOverride = databaseFactoryFfi;
  });

  tearDownAll(() {
    LocalDb.debugFactoryOverride = null;
    LocalDb.debugPathOverride = null;
    LocalDb.debugDirOverride = null;
  });

  late Directory tempDir;
  late String originalUserId;

  setUp(() async {
    originalUserId = kDemoUserId;
    tempDir = Directory.systemTemp.createTempSync('tillroad_p0_loss_');
    LocalDb.debugDirOverride = tempDir.path;
    LocalDb.debugPathOverride = null;
    await LocalDb.instance.close();
    await LocalDb.instance.switchToUser('');
    SharedPreferences.setMockInitialValues(<String, Object>{
      'api_token': 'seed-token',
      'current_user_id': 'userA',
    });
    setCurrentUserId('userA');
  });

  tearDown(() async {
    await LocalDb.instance.close();
    LocalDb.debugFactoryOverride = databaseFactoryFfi;
    LocalDb.debugDirOverride = null;
    LocalDb.debugPathOverride = null;
    setCurrentUserId(originalUserId);
    if (tempDir.existsSync()) tempDir.deleteSync(recursive: true);
  });

  /// /me 只回一个固定 id 的 MockClient。
  http.Client meClient(String id) {
    return MockClient((http.Request request) async {
      if (request.url.path.endsWith('/me')) {
        return http.Response(
          '{"id":"$id","nickname":"n","display_name":"D","masked_id":"****"}',
          200,
          headers: <String, String>{'content-type': 'application/json'},
        );
      }
      return http.Response('{}', 404);
    });
  }

  /// 往三张表各插一行最小合法数据。
  Future<void> seedRows(Database db, String userId) async {
    const String ts = '2026-01-01T00:00:00.000Z';
    await db.rawInsert(
      'INSERT INTO questions(local_id, user_id, type, stem, content_hash, created_at, updated_at) '
      'VALUES(?, ?, ?, ?, ?, ?, ?)',
      <Object?>[newLocalId(), userId, 'single', 'stem-$userId', 'hash-$userId', ts, ts],
    );
    await db.rawInsert(
      'INSERT INTO practice_sessions(local_id, user_id) VALUES(?, ?)',
      <Object?>[newLocalId(), userId],
    );
    await db.rawInsert(
      'INSERT INTO defect_tickets(local_id, user_id) VALUES(?, ?)',
      <Object?>[newLocalId(), userId],
    );
  }

  /// 所有业务表的行数快照（含零行表，验证「没被清空」）。
  Future<Map<String, int>> snapshotTables(Database db) async {
    final Map<String, int> result = <String, int>{};
    for (final String table in kLocalTableNames) {
      final List<Map<String, Object?>> rows = await db.rawQuery(
        'SELECT COUNT(*) AS c FROM $table',
      );
      result[table] = rows.first['c']! as int;
    }
    return result;
  }

  test('T1 同一账号连续 switchApiToken 三次 → 业务表行数不变', () async {
    await LocalDb.instance.switchToUser('userA');
    final Database db = await LocalDb.instance.database;
    await seedRows(db, 'userA');
    final Map<String, int> before = await snapshotTables(db);
    expect(before['questions'], 1);

    final http.Client client = meClient('userA');
    await switchApiToken('token-1', httpClient: client);
    await switchApiToken('token-2', httpClient: client);
    await switchApiToken('token-3', httpClient: client);

    final Database after = await LocalDb.instance.database;
    expect(await snapshotTables(after), before,
        reason: '同账号重输 token 不该清任何业务表');
    expect(LocalDb.instance.activeUserKey, 'userA');
  });

  test('T2 A 写数据 → 切 B → 切回 A → A 数据完整', () async {
    await LocalDb.instance.switchToUser('userA');
    final Database dbA = await LocalDb.instance.database;
    await seedRows(dbA, 'userA');
    final Map<String, int> before = await snapshotTables(dbA);

    await LocalDb.instance.switchToUser('userB');
    final Database dbB = await LocalDb.instance.database;
    expect((await snapshotTables(dbB))['questions'], 0, reason: 'B 库应为空');

    await LocalDb.instance.switchToUser('userA');
    final Database dbA2 = await LocalDb.instance.database;
    expect(await snapshotTables(dbA2), before, reason: '切回 A 数据应完整');
  });

  test('T3 改名（revision++ + 写 nickname）前后库路径/行数不变', () async {
    await LocalDb.instance.switchToUser('userA');
    final Database db = await LocalDb.instance.database;
    await seedRows(db, 'userA');
    final Map<String, int> beforeCounts = await snapshotTables(db);
    final String beforePath = db.path;
    final String beforeKey = LocalDb.instance.activeUserKey;

    final SharedPreferences prefs = await SharedPreferences.getInstance();
    await prefs.setString(
      'local_nickname_${LocalDb.userKey('userA')}',
      '本地改名',
    );
    kLocalDataRevision.value++;

    final Database after = await LocalDb.instance.database;
    expect(LocalDb.instance.activeUserKey, beforeKey);
    expect(after.path, beforePath, reason: '改名不该切库');
    expect(await snapshotTables(after), beforeCounts, reason: '改名不该清库');
    expect(
      prefs.getString('local_nickname_${LocalDb.userKey('userA')}'),
      '本地改名',
    );
  });

  test('T4 open 在途时 switchToUser → 最终连到新 key 的库', () async {
    final Completer<void> gate = Completer<void>();
    final Completer<void> entered = Completer<void>();
    int openCount = 0;
    final DatabaseFactory base = databaseFactoryFfi;
    final DatabaseFactory slow = _GateFactory(
      base,
      onOpen: () {
        openCount++;
        if (openCount == 1 && !entered.isCompleted) entered.complete();
      },
      gate: () => openCount == 1 ? gate.future : Future<void>.value(),
    );
    LocalDb.debugFactoryOverride = slow;
    await LocalDb.instance.close();
    await LocalDb.instance.switchToUser('');
    await LocalDb.instance.switchToUser('userA');

    // 启动 A 库 open，阻塞在 gate 上（不 await）。
    final Future<Database> pending = LocalDb.instance.database;
    await entered.future;

    // open 在途切到 B：generation 推进、key 改写、在途连接作废。
    await LocalDb.instance.switchToUser('userB');
    if (!gate.isCompleted) gate.complete();

    final Database finalDb = await pending;
    final String expected =
        p.join(tempDir.path, 'tillroad_local_${LocalDb.userKey('userB')}.db');
    expect(LocalDb.instance.activeUserKey, 'userB');
    expect(finalDb.path, expected, reason: '不能出现「新 key 戳 + 旧 A 连接」');
    // 新库可用（能查询），说明作废后确实重开了 B 库而不是复用旧连接。
    expect(await finalDb.rawQuery('SELECT 1 AS ok'), isNotEmpty);
  });

  test('T5 空 id 调 switchToUserIfIdentified → 不切库、保持原库', () async {
    await LocalDb.instance.switchToUser('userA');
    final Database db = await LocalDb.instance.database;
    await seedRows(db, 'userA');
    final Map<String, int> before = await snapshotTables(db);
    final String path = db.path;

    await LocalDb.instance.switchToUserIfIdentified('');
    expect(LocalDb.instance.activeUserKey, 'userA');
    await LocalDb.instance.switchToUserIfIdentified(kDefaultUserId);
    expect(LocalDb.instance.activeUserKey, 'userA');

    final Database after = await LocalDb.instance.database;
    expect(after.path, path, reason: '空 id 不切库，路径不变');
    expect(await snapshotTables(after), before, reason: '空 id 不清数据');
  });

  test('T6 改名后重输同账号 token → 昵称仍是本地改名值', () async {
    await LocalDb.instance.switchToUser('userA');
    final SharedPreferences prefs = await SharedPreferences.getInstance();
    final String key = 'local_nickname_${LocalDb.userKey('userA')}';
    await prefs.setString(key, '改名后的昵称');

    await switchApiToken('same-account-token', httpClient: meClient('userA'));

    expect(kDemoUserId, 'userA');
    expect(prefs.getString(key), '改名后的昵称',
        reason: '同账号重输 token 不该抹掉本地改名');
    expect(LocalDb.instance.activeUserKey, 'userA');
  });
}

/// 只在第一次 openDatabase 阻塞的工厂，用于 T4 构造「open 在途」竞态。
class _GateFactory implements DatabaseFactory {
  _GateFactory(this.base, {required this.onOpen, required this.gate});

  final DatabaseFactory base;
  final void Function() onOpen;
  final Future<void> Function()? gate;

  @override
  Future<Database> openDatabase(String path, {OpenDatabaseOptions? options}) async {
    onOpen();
    final Future<void>? blocker = gate?.call();
    if (blocker != null) await blocker;
    return base.openDatabase(path, options: options);
  }

  @override
  Future<String> getDatabasesPath() => base.getDatabasesPath();

  @override
  Future<void> setDatabasesPath(String path) => base.setDatabasesPath(path);

  @override
  Future<void> deleteDatabase(String path) => base.deleteDatabase(path);

  @override
  Future<bool> databaseExists(String path) => base.databaseExists(path);

  @override
  Future<void> writeDatabaseBytes(String path, Uint8List bytes) =>
      base.writeDatabaseBytes(path, bytes);

  @override
  Future<Uint8List> readDatabaseBytes(String path) =>
      base.readDatabaseBytes(path);
}
