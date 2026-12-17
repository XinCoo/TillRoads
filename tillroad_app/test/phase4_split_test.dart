// 阶段4：多账号分库隔离回归（FFI 真 SQLite，不 mock）。
//
// 覆盖 LocalDb 按 user_id 分库的三条核心契约：
//   1. 不同账号落到不同的物理库文件，彼此数据不可见；切回原账号数据仍在；
//   2. switchToUser 切回同一账号是 no-op（连接不重开、数据不丢）；
//   3. debugPathOverride 优先级高于 debugDirOverride（单库测试兼容通道）。
//
// 为什么用 FFI 真库：分库的价值全在「文件路径按 key 变化 + 旧库文件保留」
// 这两件事上，mock 掉 Database 就验不到「磁盘上真的有两个不同文件」。

import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:tillroad_app/config/api_config.dart' show kDefaultUserId;
import 'package:tillroad_app/local/local_db.dart';
import 'package:tillroad_app/local/write_queue.dart' show newLocalId;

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

  setUp(() async {
    tempDir = Directory.systemTemp.createTempSync('tillroad_p4_split_');
    LocalDb.debugDirOverride = tempDir.path;
    LocalDb.debugPathOverride = null;
    await LocalDb.instance.close();
    await LocalDb.instance.switchToUser('');
  });

  tearDown(() async {
    await LocalDb.instance.close();
    LocalDb.debugDirOverride = null;
    LocalDb.debugPathOverride = null;
    if (tempDir.existsSync()) {
      tempDir.deleteSync(recursive: true);
    }
  });

  /// COUNT(*) 的便捷读数（三张业务表都用得上）。
  Future<int> countRows(Database db, String table) async {
    final List<Map<String, Object?>> rows = await db.rawQuery(
      'SELECT COUNT(*) AS c FROM $table',
    );
    return rows.first['c']! as int;
  }

  /// 往三张表各插一行最小合法数据（只填 NOT NULL 且无默认值的列）。
  /// 返回三个 local_id，便于切回后逐字段核对。
  Future<List<String>> insertOneRowPerTable(Database db, String userId) async {
    const String ts = '2026-01-01T00:00:00.000Z';
    final String qId = newLocalId();
    final String psId = newLocalId();
    final String dtId = newLocalId();

    await db.rawInsert(
      'INSERT INTO questions(local_id, user_id, type, stem, content_hash, created_at, updated_at) '
      'VALUES(?, ?, ?, ?, ?, ?, ?)',
      <Object?>[qId, userId, 'single', 'stem-$userId', 'hash-$userId', ts, ts],
    );
    await db.rawInsert(
      'INSERT INTO practice_sessions(local_id, user_id) VALUES(?, ?)',
      <Object?>[psId, userId],
    );
    await db.rawInsert(
      'INSERT INTO defect_tickets(local_id, user_id) VALUES(?, ?)',
      <Object?>[dtId, userId],
    );
    return <String>[qId, psId, dtId];
  }

  test('分库隔离：userA 写入三表，userB 为空，切回 userA 数据恢复', () async {
    const String userA = 'userA';
    const String userB = 'userB';

    // ── 1) userA 建库写入 ──────────────────────────────────────────────────
    await LocalDb.instance.switchToUser(userA);
    expect(LocalDb.instance.activeUserKey, 'userA');
    final Database dbA = await LocalDb.instance.database;
    final List<String> ids = await insertOneRowPerTable(dbA, userA);

    // ── 2) userB 是全新空库 ────────────────────────────────────────────────
    await LocalDb.instance.switchToUser(userB);
    expect(LocalDb.instance.activeUserKey, 'userB');
    final Database dbB = await LocalDb.instance.database;
    expect(await countRows(dbB, 'questions'), 0, reason: 'userB 库应为空');
    expect(await countRows(dbB, 'practice_sessions'), 0);
    expect(await countRows(dbB, 'defect_tickets'), 0);

    // ── 3) 切回 userA：旧库文件保留，数据恢复 ────────────────────────────────
    await LocalDb.instance.switchToUser(userA);
    final Database dbA2 = await LocalDb.instance.database;
    expect(await countRows(dbA2, 'questions'), 1);
    expect(await countRows(dbA2, 'practice_sessions'), 1);
    expect(await countRows(dbA2, 'defect_tickets'), 1);

    final List<Map<String, Object?>> q = await dbA2.rawQuery(
      'SELECT local_id, user_id, stem FROM questions',
    );
    expect(q.single['local_id'], ids[0]);
    expect(q.single['user_id'], userA);
    expect(q.single['stem'], 'stem-$userA');
    for (final String table in <String>[
      'practice_sessions',
      'defect_tickets',
    ]) {
      final List<Map<String, Object?>> rows = await dbA2.rawQuery(
        'SELECT local_id, user_id FROM $table',
      );
      expect(rows.single['user_id'], userA);
    }
    expect(
      (await dbA2.rawQuery('SELECT local_id FROM practice_sessions'))
          .single['local_id'],
      ids[1],
    );
    expect(
      (await dbA2.rawQuery('SELECT local_id FROM defect_tickets'))
          .single['local_id'],
      ids[2],
    );

    // ── 4) 磁盘上确实是两个不同文件 + userKey 口径 ──────────────────────────
    expect(
      File(p.join(tempDir.path, 'tillroad_local_userA.db')).existsSync(),
      isTrue,
    );
    expect(
      File(p.join(tempDir.path, 'tillroad_local_userB.db')).existsSync(),
      isTrue,
    );
    expect(LocalDb.userKey('userA'), 'userA');
    expect(LocalDb.userKey(''), '');
    expect(LocalDb.userKey(kDefaultUserId), '');
  });

  test('switchToUser 切回同一账号是 no-op：连接不变、数据仍在', () async {
    const String userC = 'userC';

    await LocalDb.instance.switchToUser(userC);
    expect(LocalDb.instance.activeUserKey, 'userC');
    final Database db1 = await LocalDb.instance.database;
    await db1.rawInsert(
      'INSERT INTO defect_tickets(local_id, user_id) VALUES(?, ?)',
      <Object?>[newLocalId(), userC],
    );
    expect(await countRows(db1, 'defect_tickets'), 1);

    // 再次切到同一账号：no-op，不应重开连接。
    await LocalDb.instance.switchToUser(userC);
    expect(LocalDb.instance.activeUserKey, 'userC');
    final Database db2 = await LocalDb.instance.database;
    expect(identical(db1, db2), isTrue, reason: '切回同一账号不应重开连接');
    expect(await countRows(db2, 'defect_tickets'), 1);

    // 切走再切回：库文件未删，数据还在。
    await LocalDb.instance.switchToUser('userB');
    expect(
      await countRows(await LocalDb.instance.database, 'defect_tickets'),
      0,
    );
    await LocalDb.instance.switchToUser(userC);
    final Database db3 = await LocalDb.instance.database;
    expect(await countRows(db3, 'defect_tickets'), 1);
  });

  test('debugPathOverride 优先于 debugDirOverride：仍打开固定文件', () async {
    final String fixedPath = p.join(tempDir.path, 'fixed_override.db');
    final Directory otherDir = Directory.systemTemp.createTempSync(
      'tillroad_p4_other_',
    );
    addTearDown(() {
      if (otherDir.existsSync()) otherDir.deleteSync(recursive: true);
    });

    LocalDb.debugPathOverride = fixedPath;
    LocalDb.debugDirOverride = otherDir.path;

    await LocalDb.instance.switchToUser('userD');
    expect(LocalDb.instance.activeUserKey, 'userD');
    final Database db = await LocalDb.instance.database;
    await db.rawInsert(
      'INSERT INTO defect_tickets(local_id, user_id) VALUES(?, ?)',
      <Object?>[newLocalId(), 'userD'],
    );

    expect(
      File(fixedPath).existsSync(),
      isTrue,
      reason: '应打开 debugPathOverride 指定的固定文件',
    );
    expect(
      File(p.join(otherDir.path, 'tillroad_local_userD.db')).existsSync(),
      isFalse,
      reason: 'debugDirOverride 应被 debugPathOverride 完全忽略',
    );
    expect(await countRows(db, 'defect_tickets'), 1);
  });
}
