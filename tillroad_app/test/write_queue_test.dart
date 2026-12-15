// 缺陷单写路径的单元测试 —— 第二轮本地化口径。
//
// 为什么要用 FFI：`sqflite` 在 `flutter test` 的宿主环境（Windows）没有平台实现，
// 直接调用会抛 `MissingPluginException`。`sqflite_common_ffi` 把同一套 Dart API
// 桥接到宿主原生的 sqlite3，行为与移动端一致。
//
// 每个用例一个独立临时库文件；用例之间重置 [LocalDb] 单例（全局状态）。
//
// 第二轮：缺陷单写操作全部本地落库，不再写 pending_operations；
// markAction 只改 actions 行（done + sync_state=synced），不推进 ticket.status；
// markAction 只改 actions 行（done + sync_state=synced），不推进 ticket.version；
// 批次 1 起：当该单全部动作都 done 且 status 仍为 ANALYZED 时，同一事务内
// 自动推进 ticket.status → ACTION_DONE（修复 ANALYZED 永远进不了 V1 的死锁）。
// beginVerification 由 ACTION_DONE → V1；WriteQueueStatus 的同步/冲突接口
// 只保留兼容签名，恒返回 0 / 空。本文件按这一口径断言。
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:tillroad_app/local/local.dart';

void main() {
  setUpAll(() {
    sqfliteFfiInit();
    LocalDb.debugFactoryOverride = databaseFactoryFfi;
  });

  late Directory tempDir;
  late String dbPath;

  setUp(() async {
    tempDir = await Directory.systemTemp.createTemp('tillroad_wq_test_');
    dbPath = p.join(tempDir.path, 'wq.db');
    LocalDb.debugPathOverride = dbPath;
    await LocalDb.instance.close();
  });

  tearDown(() async {
    await LocalDb.instance.close();
    LocalDb.debugPathOverride = null;
    if (tempDir.existsSync()) {
      tempDir.deleteSync(recursive: true);
    }
  });

  /// 建一张缺陷单，返回 local id。状态默认 ANALYZED（建单即归因）。
  Future<String> seedTicket({
    required String localId,
    String status = 'ANALYZED',
    int version = 1,
  }) async {
    final Database db = await LocalDb.instance.database;
    await LocalDaos.defectTickets.insert(db, <String, Object?>{
      'local_id': localId,
      'server_id': '$localId-srv',
      'sync_state': SyncState.synced,
      'user_id': 'u-1',
      'exam_profile_id': 'p-1',
      'q_type': '判断推理',
      'error_layer': '方法不会',
      'error_cause': '没有先画图再列方程',
      'priority': 'P1',
      'status': status,
      'verification_round': 1,
      'reopen_count': 0,
      'created_at': '2026-11-22T00:00:00.000Z',
      'updated_at': '2026-11-22T00:00:00.000Z',
      'version': version,
    });
    return localId;
  }

  Future<void> seedAction(
    String ticketLocalId, {
    required String actionId,
    int version = 1,
    bool done = false,
  }) async {
    final Database db = await LocalDb.instance.database;
    await LocalDaos.actions.insert(db, <String, Object?>{
      'local_id': actionId,
      'server_id': '$actionId-srv',
      'sync_state': SyncState.synced,
      'defect_ticket_local_id': ticketLocalId,
      'content': '整理解题步骤卡片',
      'done': done ? 1 : 0,
      'due': null,
      'created_at': '2026-11-22T00:00:00.000Z',
      'updated_at': '2026-11-22T00:00:00.000Z',
      'version': version,
    });
  }

  Future<Map<String, Object?>?> actionRow(String actionId) async {
    final Database db = await LocalDb.instance.database;
    return LocalDaos.actions.getByPk(db, actionId);
  }

  Future<Map<String, Object?>?> ticketRow(String ticketId) async {
    final Database db = await LocalDb.instance.database;
    return LocalDaos.defectTickets.getByPk(db, ticketId);
  }

  Future<List<Map<String, Object?>>> pendingRows() async {
    final Database db = await LocalDb.instance.database;
    return db.query('pending_operations');
  }

  group('enqueueMarkAction：纯本地标记，只改动作行', () {
    test('标记后 done=1、sync_state 仍 synced、version 不变，且不入队', () async {
      await seedTicket(localId: 'dt-1', version: 7);
      await seedAction('dt-1', actionId: 'ac-1', version: 3);

      await WriteQueue.enqueueMarkAction(
        ticketId: 'dt-1',
        actionId: 'ac-1',
        done: true,
      );

      final Map<String, Object?>? row = await actionRow('ac-1');
      expect(row, isNotNull);
      expect(row!['done'], 1);
      expect(row[Col.syncState], SyncState.synced);
      expect(
        row[Col.version],
        3,
        reason: 'R4a 修正：乐观锁基准是动作自己的 version，本地写不应改动它。',
      );
      final Map<String, Object?>? ticket = await ticketRow('dt-1');
      expect(
        ticket![Col.version],
        7,
        reason: '云端 actions.markDone 只写 actions 表，缺陷单 version 不动。',
      );
      expect(await pendingRows(), isEmpty, reason: '第二轮本地化不应写 pending_operations');
      expect(await WriteQueueStatus.pendingOpCount('dt-1'), 0);
    });

    test('一张单两条动作：只标记第二条，第一条不受影响', () async {
      await seedTicket(localId: 'dt-2');
      await seedAction('dt-2', actionId: 'ac-a', version: 2, done: true);
      await seedAction('dt-2', actionId: 'ac-b', version: 1);

      await WriteQueue.enqueueMarkAction(
        ticketId: 'dt-2',
        actionId: 'ac-b',
        done: true,
      );

      final Map<String, Object?>? first = await actionRow('ac-a');
      final Map<String, Object?>? second = await actionRow('ac-b');
      expect(first!['done'], 1);
      expect(first[Col.version], 2, reason: '已标记过的动作不应被再次改动');
      expect(second!['done'], 1);
      expect(second[Col.version], 1, reason: '用的是第二条动作自己的 version');
      expect(await pendingRows(), isEmpty);
    });

    test('动作行 version 缺失（列默认 1）不影响本地标记', () async {
      final Database db = await LocalDb.instance.database;
      await seedTicket(localId: 'dt-3', version: 9);
      await LocalDaos.actions.insert(db, <String, Object?>{
        'local_id': 'ac-x',
        'server_id': 'ac-x-srv',
        'sync_state': SyncState.synced,
        'defect_ticket_local_id': 'dt-3',
        'content': '重做同类题 5 道',
        'done': 0,
        'due': null,
        'created_at': '2026-11-22T00:00:00.000Z',
        'updated_at': '2026-11-22T00:00:00.000Z',
        // 故意不写 version，触发列默认值 1。
      });

      await WriteQueue.enqueueMarkAction(
        ticketId: 'dt-3',
        actionId: 'ac-x',
        done: true,
      );

      final Map<String, Object?>? row = await actionRow('ac-x');
      expect(row!['done'], 1);
      expect(row[Col.version], 1);
      expect(row[Col.syncState], SyncState.synced);
      expect(await pendingRows(), isEmpty);
    });

    test('动作行被本地标记为 done 且 sync_state 保持 synced', () async {
      await seedTicket(localId: 'dt-4');
      await seedAction('dt-4', actionId: 'ac-2');

      await WriteQueue.enqueueMarkAction(
        ticketId: 'dt-4',
        actionId: 'ac-2',
        done: true,
      );

      final Map<String, Object?>? row = await actionRow('ac-2');
      expect(row, isNotNull);
      expect(row!['done'], 1);
      expect(
        row[Col.syncState],
        SyncState.synced,
        reason: '纯本地写没有待推送状态，本地一致即 synced。',
      );
    });
    test('全部动作 done 时同一事务推进 status → ACTION_DONE', () async {
      await seedTicket(localId: 'dt-20');
      await seedAction('dt-20', actionId: 'ac-20a');
      await seedAction('dt-20', actionId: 'ac-20b');

      final WriteQueueResult first = await WriteQueue.enqueueMarkAction(
        ticketId: 'dt-20',
        actionId: 'ac-20a',
        done: true,
      );
      expect(first.status, 'ANALYZED', reason: '还有动作未完成，状态不动');
      expect((await ticketRow('dt-20'))!['status'], 'ANALYZED');

      final WriteQueueResult second = await WriteQueue.enqueueMarkAction(
        ticketId: 'dt-20',
        actionId: 'ac-20b',
        done: true,
      );
      expect(second.status, 'ACTION_DONE');
      final Map<String, Object?>? ticket = await ticketRow('dt-20');
      expect(ticket!['status'], 'ACTION_DONE');
      expect(ticket[Col.version], 1, reason: '本地推进不改 version');
      expect(await pendingRows(), isEmpty);

      // 随后进入验证应能到 V1。
      final WriteQueueResult begun = await WriteQueue.enqueueBeginVerification(
        ticketId: 'dt-20',
        baseVersion: 1,
      );
      expect(begun.status, 'V1');
      expect((await ticketRow('dt-20'))!['status'], 'V1');
    });

    test('部分动作 done 时 status 保持 ANALYZED', () async {
      await seedTicket(localId: 'dt-21');
      await seedAction('dt-21', actionId: 'ac-21a');
      await seedAction('dt-21', actionId: 'ac-21b');

      final WriteQueueResult r = await WriteQueue.enqueueMarkAction(
        ticketId: 'dt-21',
        actionId: 'ac-21a',
        done: true,
      );
      expect(r.status, 'ANALYZED');
      expect((await ticketRow('dt-21'))!['status'], 'ANALYZED');
    });

    test('找不到动作时抛 LocalValidationException（ACTION_NOT_FOUND）', () async {
      await seedTicket(localId: 'dt-5');
      expect(
        () => WriteQueue.enqueueMarkAction(
          ticketId: 'dt-5',
          actionId: 'ac-missing',
          done: true,
        ),
        throwsA(
          isA<LocalValidationException>().having(
            (LocalValidationException e) => e.code,
            'code',
            'ACTION_NOT_FOUND',
          ),
        ),
      );
    });

    test('pendingOpCount 兼容接口对 local_id / server_id 恒返回 0', () async {
      await seedTicket(localId: 'dt-9');
      await seedAction('dt-9', actionId: 'ac-5');
      await WriteQueue.enqueueMarkAction(
        ticketId: 'dt-9',
        actionId: 'ac-5',
        done: true,
      );
      expect(
        await WriteQueueStatus.pendingOpCount('dt-9'),
        0,
        reason: '纯本地写，队列恒空。',
      );
      expect(
        await WriteQueueStatus.pendingOpCount('dt-9-srv'),
        0,
        reason: '兼容接口认 server_id，但结果仍是 0。',
      );
      expect(await pendingRows(), isEmpty);
    });
  });

  group('enqueueBeginVerification：门禁与状态机', () {
    test('没有动作时抛 NO_ACTIONS', () async {
      await seedTicket(localId: 'dt-6');
      expect(
        () => WriteQueue.enqueueBeginVerification(
          ticketId: 'dt-6',
          baseVersion: 1,
        ),
        throwsA(
          isA<LocalValidationException>().having(
            (LocalValidationException e) => e.code,
            'code',
            'NO_ACTIONS',
          ),
        ),
      );
    });

    test('动作未全部完成时抛 ACTIONS_NOT_DONE', () async {
      await seedTicket(localId: 'dt-7');
      await seedAction('dt-7', actionId: 'ac-3');
      expect(
        () => WriteQueue.enqueueBeginVerification(
          ticketId: 'dt-7',
          baseVersion: 1,
        ),
        throwsA(
          isA<LocalValidationException>().having(
            (LocalValidationException e) => e.code,
            'code',
            'ACTIONS_NOT_DONE',
          ),
        ),
      );
    });

    test('ANALYZED 直接进入验证抛 ILLEGAL_DEFECT_TRANSITION', () async {
      await seedTicket(localId: 'dt-8a', version: 4);
      await seedAction('dt-8a', actionId: 'ac-4a', done: true);

      // 第二轮与 core 同口径：必须先 ACTION_DONE 才能 V1。
      expect(
        () => WriteQueue.enqueueBeginVerification(
          ticketId: 'dt-8a',
          baseVersion: 4,
        ),
        throwsA(
          isA<LocalValidationException>().having(
            (LocalValidationException e) => e.code,
            'code',
            'ILLEGAL_DEFECT_TRANSITION',
          ),
        ),
      );
      final Map<String, Object?>? ticket = await ticketRow('dt-8a');
      expect(ticket!['status'], 'ANALYZED', reason: '非法跳转不应改动状态');
      expect(await pendingRows(), isEmpty);
    });

    test('动作已完成且显式推进到 ACTION_DONE 后进入 V1（纯本地、零队列）', () async {
      final Database db = await LocalDb.instance.database;
      await seedTicket(localId: 'dt-8', version: 4);
      await seedAction('dt-8', actionId: 'ac-4', done: true);
      // 显式把状态推到 ACTION_DONE（模拟已由 markAction 自动推进后的快照）。
      await LocalDaos.defectTickets.update(db, 'dt-8', <String, Object?>{
        'status': 'ACTION_DONE',
      });

      final WriteQueueResult result = await WriteQueue.enqueueBeginVerification(
        ticketId: 'dt-8',
        baseVersion: 4,
      );

      expect(result.status, 'V1');
      expect(result.opId, 0);
      final Map<String, Object?>? ticket = await ticketRow('dt-8');
      expect(ticket!['status'], 'V1');
      expect(ticket[Col.syncState], SyncState.synced);
      expect(ticket[Col.version], 4, reason: '本地进入验证不改 version');
      expect(await pendingRows(), isEmpty);
    });
  });

  group('WriteQueueStatus 兼容接口：纯本地无冲突，clearConflicts 为 no-op', () {
    test('ticketIdsInConflict 恒空、clearConflicts 恒 0 且不改库', () async {
      final Database db = await LocalDb.instance.database;
      await seedTicket(localId: 'dt-10');
      await LocalDaos.pending.enqueue(
        db,
        PendingOperation(
          opId: 0,
          entityType: 'defect_ticket',
          entityLocalId: 'dt-10',
          operation: 'PATCH',
          pathTemplate: '/defect-tickets/{server_id}/actions/{action_server_id}',
          payload: '{}',
          baseVersion: 1,
          status: PendingStatus.conflict,
          retryCount: 0,
          nextRetryAt: null,
          lastError: '该单已被修改',
          createdAt: '2026-11-22T00:00:00.000Z',
        ),
      );
      await LocalDaos.defectTickets.update(db, 'dt-10', <String, Object?>{
        Col.syncState: SyncState.conflict,
      });

      expect(await WriteQueueStatus.ticketIdsInConflict(), isEmpty);
      expect(await WriteQueueStatus.clearConflicts('dt-10'), 0);
      final Map<String, Object?>? ticket = await ticketRow('dt-10');
      expect(
        ticket![Col.syncState],
        SyncState.conflict,
        reason: '兼容接口是 no-op，不应真的改本地行。',
      );
      expect(await LocalDaos.pending.count(db), 1);
    });

    test('clearConflicts 不会连带删掉待推送的正常操作', () async {
      final Database db = await LocalDb.instance.database;
      await seedTicket(localId: 'dt-11');
      for (final int status in <int>[PendingStatus.conflict, PendingStatus.pending]) {
        await LocalDaos.pending.enqueue(
          db,
          PendingOperation(
            opId: 0,
            entityType: 'defect_ticket',
            entityLocalId: 'dt-11',
            operation: 'PATCH',
            pathTemplate: '/defect-tickets/{server_id}/analyze',
            payload: '{}',
            baseVersion: 1,
            status: status,
            retryCount: 0,
            nextRetryAt: null,
            lastError: null,
            createdAt: '2026-11-22T00:00:00.000Z',
          ),
        );
      }
      expect(await WriteQueueStatus.clearConflicts('dt-11'), 0);
      expect(
        await LocalDaos.pending.count(db),
        2,
        reason: '兼容接口是 no-op，两行都应原样保留。',
      );
    });
  });
}
