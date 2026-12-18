// 阶段6-B B3：题目「已归因」徽标 —— 最近单查询的数据面验收。
//
// 覆盖：空表未命中、同题多单取最近、用户隔离、老数据仅 question_id、
// 建新单后重查刷新（对应页面 kLocalDataRevision listener 重新预取）。

import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:tillroad_app/config/api_config.dart' show kDemoUserId;
import 'package:tillroad_app/config/local_config.dart' show kLocalDbReady;
import 'package:tillroad_app/local/dao/dao_base.dart' show SyncState;
import 'package:tillroad_app/local/dao/table_daos.dart' show DefectTicketsDao;
import 'package:tillroad_app/local/local_db.dart' show LocalDb;

void main() {
  setUpAll(() {
    sqfliteFfiInit();
    LocalDb.debugFactoryOverride = databaseFactoryFfi;
    SharedPreferences.setMockInitialValues(<String, Object>{
      'api_token': 'unit-test-token',
    });
  });

  late Directory tempDir;
  late String dbPath;

  setUp(() async {
    tempDir = await Directory.systemTemp.createTemp('tillroad_badge_test_');
    dbPath = p.join(tempDir.path, 'test.db');
    LocalDb.debugPathOverride = dbPath;
    await LocalDb.instance.close();
    kLocalDbReady = true;
  });

  tearDown(() async {
    await LocalDb.instance.close();
    LocalDb.debugPathOverride = null;
    kLocalDbReady = false;
    if (tempDir.existsSync()) {
      tempDir.deleteSync(recursive: true);
    }
  });

  Future<Database> openDb() => LocalDb.instance.database;

  const DefectTicketsDao dao = DefectTicketsDao();

  Future<void> seedTicket(
    Database db, {
    required String localId,
    String? serverId,
    String? userId,
    String? questionLocalId,
    String? questionId,
    required String createdAt,
  }) {
    return db.insert('defect_tickets', <String, Object?>{
      'local_id': localId,
      'server_id': serverId,
      'sync_state': SyncState.synced,
      'user_id': userId ?? kDemoUserId,
      'question_id': questionId,
      'question_local_id': questionLocalId,
      'status': 'DRAFT',
      'created_at': createdAt,
      'updated_at': createdAt,
      'version': 1,
    });
  }

  test('① 无 defect_tickets 时返回 null（徽标未命中）', () async {
    final Database db = await openDb();
    expect(
      await dao.latestTicketIdByQuestion(db, kDemoUserId, 'q-1'),
      isNull,
    );
  });

  test('② 同题两单取 created_at 最近一张，id = server_id ?? local_id', () async {
    final Database db = await openDb();
    await seedTicket(
      db,
      localId: 'old-local',
      serverId: 'old-server',
      questionLocalId: 'q-1',
      createdAt: '2026-01-01T00:00:00.000',
    );
    // 新单没有 server_id，应回落到 local_id。
    await seedTicket(
      db,
      localId: 'new-local',
      questionLocalId: 'q-1',
      createdAt: '2026-03-01T00:00:00.000',
    );
    expect(
      await dao.latestTicketIdByQuestion(db, kDemoUserId, 'q-1'),
      'new-local',
    );
  });

  test('③ 另一用户 user_id 的单不命中（用户隔离）', () async {
    final Database db = await openDb();
    await seedTicket(
      db,
      localId: 'other-local',
      userId: 'another-user',
      questionLocalId: 'q-1',
      createdAt: '2026-04-01T00:00:00.000',
    );
    expect(
      await dao.latestTicketIdByQuestion(db, kDemoUserId, 'q-1'),
      isNull,
    );
    expect(
      await dao.latestTicketIdByQuestion(db, 'another-user', 'q-1'),
      'other-local',
    );
  });

  test('④ 旧数据仅 question_id 命中（question_local_id 为空）', () async {
    final Database db = await openDb();
    await seedTicket(
      db,
      localId: 'legacy-local',
      serverId: 'legacy-server',
      questionId: 'server-q-9',
      createdAt: '2026-02-01T00:00:00.000',
    );
    expect(
      await dao.latestTicketIdByQuestion(db, kDemoUserId, 'server-q-9'),
      'legacy-server',
    );
  });

  test('⑤ 建新单后重查返回新 ticket id（模拟 revision 后即时刷新）', () async {
    final Database db = await openDb();
    await seedTicket(
      db,
      localId: 'ticket-1',
      serverId: 'server-1',
      questionLocalId: 'q-2',
      createdAt: '2026-01-01T00:00:00.000',
    );
    expect(
      await dao.latestTicketIdByQuestion(db, kDemoUserId, 'q-2'),
      'server-1',
    );

    // 模拟 DefectCreatePage 提交 ++kLocalDataRevision 后页面 listener 重新预取。
    await seedTicket(
      db,
      localId: 'ticket-2',
      serverId: 'server-2',
      questionLocalId: 'q-2',
      createdAt: '2026-06-01T00:00:00.000',
    );
    expect(
      await dao.latestTicketIdByQuestion(db, kDemoUserId, 'q-2'),
      'server-2',
    );
  });
}
