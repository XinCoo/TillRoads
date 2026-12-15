// 第二轮缺陷单本地化：离线五操作端到端 + 题面快照 + 删题级联。
//
// 测试只用 sqflite_common_ffi 的宿主 SQLite，全程不调用 ApiClient / DefectApi /
// PushEngine 的任何方法，因此「无云端请求」由静态事实保证；同时断言
// pending_operations 与所有同步元数据停留在「本地已一致」状态。
//
// 与 defect_local_v5_test.dart / local_import_test.dart 同一套 DB 搭法：
// 每个用例一个临时库文件，避免 LocalDb 单例的残留连接串扰。

import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:tillroad_app/config/api_config.dart' show kDemoUserId;
import 'package:tillroad_app/mock/defects_mock.dart' show DefectTicket;
import 'package:tillroad_app/local/dao/dao_base.dart';
import 'package:tillroad_app/local/dao/table_daos.dart';
import 'package:tillroad_app/local/local.dart';
import 'package:tillroad_app/local/defect_cascade.dart'
    show countLinkedTickets, deleteQuestionsWithTickets;
import 'package:tillroad_app/local/question_snapshot.dart';
import 'package:tillroad_app/local/write_queue.dart';

void main() {
  setUpAll(() {
    sqfliteFfiInit();
    LocalDb.debugFactoryOverride = databaseFactoryFfi;
  });

  late Directory tempDir;
  late String dbPath;

  setUp(() async {
    tempDir = await Directory.systemTemp.createTemp('tillroad_defect_e2e_');
    dbPath = p.join(tempDir.path, 'test.db');
    LocalDb.debugPathOverride = dbPath;
    await LocalDb.instance.close();
  });

  tearDown(() async {
    await LocalDb.instance.close();
    LocalDb.debugPathOverride = null;
    if (tempDir.existsSync()) tempDir.deleteSync(recursive: true);
  });

  Future<Database> openDb() => LocalDb.instance.database;

  /// 与 local_import_test.dart 的 seedProfile 同口径。
  Future<String> seedProfile(Database db) async {
    const String id = 'e2e-profile-1';
    final String now = nowIso();
    await LocalDaos.examProfiles.insert(db, <String, Object?>{
      Col.localId: id,
      Col.serverId: null,
      Col.syncState: SyncState.synced,
      Col.userId: kDemoUserId,
      'target_label': '端到端测试目标',
      'status': 'active',
      Col.createdAt: now,
      Col.updatedAt: now,
      Col.version: 1,
    });
    return id;
  }

  /// 插一道带 options JSON 的本地题，返回 questions.local_id。
  Future<String> seedQuestion(
    Database db, {
    required String localId,
    String? serverId,
    String stem = '下列关于充分条件的说法正确的是？',
    String answer = 'A',
    String type = 'choice',
  }) async {
    final List<Map<String, Object?>> options = <Map<String, Object?>>[
      <String, Object?>{'key': 'A', 'text': '甲是乙的充分条件'},
      <String, Object?>{'key': 'B', 'text': '甲是乙的必要条件'},
    ];
    await db.insert('questions', <String, Object?>{
      'local_id': localId,
      'server_id': serverId,
      'user_id': kDemoUserId,
      'type': type,
      'stem': stem,
      'options': jsonEncode(options),
      'answer': answer,
      'content_hash': 'e2e-hash-$localId',
      Col.createdAt: '2026-12-15T00:00:00.000Z',
      Col.updatedAt: '2026-12-15T00:00:00.000Z',
    });
    return localId;
  }

  /// 本地五操作全程不得产生任何待推送 / 冲突 / 脏行。
  Future<void> expectFullyLocal(Database db) async {
    final List<Map<String, Object?>> pending =
        await db.query('pending_operations');
    expect(pending, isEmpty, reason: '第二轮本地化不应写入 pending_operations');

    final List<Map<String, Object?>> tickets =
        await db.query('defect_tickets', columns: <String>['sync_state']);
    expect(
      tickets.every((Map<String, Object?> t) => t['sync_state'] == SyncState.synced),
      isTrue,
      reason: '所有缺陷单都应是 synced',
    );

    expect(await WriteQueueStatus.pendingOpCount('e2e'), 0);
    expect(await WriteQueueStatus.ticketIdsInConflict(), isEmpty);
  }

  group('离线五操作全链路', () {
    test('建单→归因→标记动作→进入验证→提交验证，全程零云端请求', () async {
      final Database db = await openDb();
      final String profileId = await seedProfile(db);
      const String qLocalId = 'e2e-q-1';
      await seedQuestion(db, localId: qLocalId, serverId: 'e2e-q-1-srv');

      // ① 建单即归因。
      final WriteQueueResult created = await WriteQueue.enqueueCreateDefect(
        userId: kDemoUserId,
        examProfileId: profileId,
        qType: 'single',
        errorCause: '没有先画草图就把充要条件当成充分条件',
        errorLayer: '识别',
        questionId: qLocalId,
        actions: const <String>['重做一遍', '整理错题'],
      );
      expect(created.opId, 0);
      expect(created.status, 'ANALYZED');
      final String ticketId = created.ticketLocalId;
      await expectFullyLocal(db);

      // 题面四快照：与题面一致，question_local_id 已解析。
      final QuestionSnapshotRow? snap =
          await LocalDaos.defectTickets.readSnapshot(db, ticketId);
      expect(snap, isNotNull);
      expect(snap!.hasSnapshot, isTrue);
      expect(snap.questionLocalId, qLocalId);
      expect(snap.stem, '下列关于充分条件的说法正确的是？');
      expect(snapshotFromRow(snap)!.parsedOptions, <Map<String, Object?>>[
        <String, Object?>{'key': 'A', 'text': '甲是乙的充分条件'},
        <String, Object?>{'key': 'B', 'text': '甲是乙的必要条件'},
      ]);
      expect(snap.answer, 'A');
      expect(snapshotFromRow(snap)!.questionType, 'choice');
      await expectFullyLocal(db);

      // ② 两条处理动作全勾完成。
      final List<Map<String, Object?>> actions =
          await LocalDaos.actions.listByTicket(db, ticketId);
      expect(actions.length, 2);
      for (final Map<String, Object?> action in actions) {
        final WriteQueueResult marked = await WriteQueue.enqueueMarkAction(
          ticketId: ticketId,
          actionId: action[Col.localId]! as String,
          done: true,
        );
        expect(marked.ticketLocalId, ticketId);
        expect(marked.opId, 0);
      }
      final List<Map<String, Object?>> doneActions =
          await LocalDaos.actions.listByTicket(db, ticketId);
      expect(doneActions.every((Map<String, Object?> a) => a['done'] == 1), isTrue);
      await expectFullyLocal(db);

      // 第二轮口径：markAction 只勾动作，不自动推进 ticket.status；
      // 页面在最后一条动作完成后显式推进到 ACTION_DONE 再进验证。
      await LocalDaos.defectTickets.update(db, ticketId, <String, Object?>{
        'status': 'ACTION_DONE',
        Col.updatedAt: nowIso(),
      });
      expect(
        (await LocalDaos.defectTickets.getByLocalId(db, ticketId))!['status'],
        'ACTION_DONE',
      );

      // ③ 进入验证 → V1。
      final WriteQueueResult begun = await WriteQueue.enqueueBeginVerification(
        ticketId: ticketId,
        baseVersion: 1,
      );
      expect(begun.status, 'V1');
      expect(begun.opId, 0);
      expect(
        (await LocalDaos.defectTickets.getByLocalId(db, ticketId))!['status'],
        'V1',
      );
      await expectFullyLocal(db);

      // ④ 提交 V1 → V2。
      final WriteQueueResult submitted = await WriteQueue.enqueueSubmitVerification(
        ticketId: ticketId,
        stage: 'V1',
        verifyType: 'redo_hidden',
        result: 'pass',
        baseVersion: 1,
      );
      expect(submitted.status, 'V2');
      expect(submitted.opId, 0);
      final Map<String, Object?>? finalRow =
          await LocalDaos.defectTickets.getByLocalId(db, ticketId);
      expect(finalRow?['status'], 'V2');
      final List<Map<String, Object?>> verifications =
          await LocalDaos.verifications.listByTicket(db, ticketId);
      expect(verifications, hasLength(1));
      expect(verifications.single['stage'], 'V1');
      expect(verifications.single['result'], 'pass');
      await expectFullyLocal(db);
    });

    test('状态机前置拦截：DRAFT 跳阶段 + 归因禁用语', () async {
      final Database db = await openDb();
      final String profileId = await seedProfile(db);

      // 不带 errorLayer → DRAFT 草稿。
      final WriteQueueResult draft = await WriteQueue.enqueueCreateDefect(
        userId: kDemoUserId,
        examProfileId: profileId,
        qType: 'single',
        errorCause: '具体错因：条件关系没分清',
      );
      expect(draft.status, 'DRAFT');

      expect(
        () => WriteQueue.enqueueSubmitVerification(
          ticketId: draft.ticketLocalId,
          stage: 'V1',
          verifyType: 'redo_hidden',
          result: 'pass',
          baseVersion: 1,
        ),
        throwsA(
          isA<LocalValidationException>().having(
            (LocalValidationException e) => e.code,
            'code',
            'INVALID_VERIFICATION_STAGE',
          ),
        ),
      );

      // 归因写禁用语「粗心」→ 建单即归因时本地拦下。
      expect(
        () => WriteQueue.enqueueCreateDefect(
          userId: kDemoUserId,
          examProfileId: profileId,
          qType: 'single',
          errorCause: '粗心',
          errorLayer: '识别',
        ),
        throwsA(
          isA<LocalValidationException>().having(
            (LocalValidationException e) => e.code,
            'code',
            'FORBIDDEN_PHRASE_IN_ERROR_CAUSE',
          ),
        ),
      );

      await expectFullyLocal(db);
    });

    test('快照兜底读取：题面来自快照，题目不存在时无快照', () async {
      final Database db = await openDb();
      final String profileId = await seedProfile(db);
      const String questionId = 'e2e-snapshot-q';
      await seedQuestion(db, localId: questionId, serverId: 'q-srv-1');

      final WriteQueueResult withQuestion = await WriteQueue.enqueueCreateDefect(
        userId: kDemoUserId,
        examProfileId: profileId,
        qType: 'single',
        errorCause: '条件与结论颠倒',
        errorLayer: '识别',
        questionId: questionId,
      );

      // 详情模型本身不带题面字段；题面通过 DAO 的快照读取。
      final DefectTicket? detail =
          await loadDefectTicketById(kDemoUserId, withQuestion.ticketLocalId);
      expect(detail, isNotNull);
      expect(detail!.qType, 'single');
      expect(detail.actions, isEmpty);

      final QuestionSnapshotRow? row =
          await LocalDaos.defectTickets.readSnapshot(db, withQuestion.ticketLocalId);
      expect(row, isNotNull);
      expect(row!.hasSnapshot, isTrue);
      expect(row.questionLocalId, questionId);
      final QuestionSnapshot? snapshot = snapshotFromRow(row);
      expect(snapshot, isNotNull);
      expect(snapshot!.stem, '下列关于充分条件的说法正确的是？');
      expect(snapshot.answer, 'A');
      expect(snapshot.questionType, 'choice');
      expect(
        snapshot.parsedOptions,
        <Object?>[
          <String, Object?>{'key': 'A', 'text': '甲是乙的充分条件'},
          <String, Object?>{'key': 'B', 'text': '甲是乙的必要条件'},
        ],
      );

      // questionId 指向不存在的题：不写 question_local_id（它只存真实本地题 id），
      // 旧列 question_id 仍保留原值供详情页回落；hasSnapshot 为 false。
      final WriteQueueResult withoutQuestion = await WriteQueue
          .enqueueCreateDefect(
        userId: kDemoUserId,
        examProfileId: profileId,
        qType: 'single',
        errorCause: '找不到的题',
        errorLayer: '识别',
        questionId: 'missing-question-id',
      );
      final QuestionSnapshotRow? emptyRow = await LocalDaos.defectTickets
          .readSnapshot(db, withoutQuestion.ticketLocalId);
      expect(emptyRow, isNotNull);
      expect(emptyRow!.hasSnapshot, isFalse);
      expect(emptyRow.questionLocalId, isNull);
      final Map<String, Object?>? rawTicket = await db.query(
        'defect_tickets',
        columns: <String>['question_id', 'question_local_id'],
        where: 'local_id = ?',
        whereArgs: <Object?>[withoutQuestion.ticketLocalId],
      ).then((List<Map<String, Object?>> rows) => rows.isEmpty ? null : rows.first);
      expect(rawTicket!['question_id'], 'missing-question-id');
      expect(rawTicket['question_local_id'], isNull);
      expect(snapshotFromRow(emptyRow), isNull);

      await expectFullyLocal(db);
    });

    test('删题级联：物理删掉 questions 行后仍可按题 id 反查缺陷单', () async {
      final Database db = await openDb();
      final String profileId = await seedProfile(db);
      const String questionId = 'e2e-cascade-q';
      await seedQuestion(db, localId: questionId);

      final WriteQueueResult created = await WriteQueue.enqueueCreateDefect(
        userId: kDemoUserId,
        examProfileId: profileId,
        qType: 'single',
        errorCause: '概念混淆',
        errorLayer: '概念不清',
        questionId: questionId,
      );
      expect(
        (await LocalDaos.defectTickets
                .listByQuestionLocalId(db, questionId))
            .map((Map<String, Object?> r) => r[Col.localId] as String),
        contains(created.ticketLocalId),
      );

      // 手动模拟本地删题，缺陷单及题面快照都不应随题消失。
      final int deleted = await db.delete(
        'questions',
        where: 'local_id = ?',
        whereArgs: <Object?>[questionId],
      );
      expect(deleted, 1);
      expect(
        await LocalDaos.defectTickets.getByLocalId(db, created.ticketLocalId),
        isNotNull,
      );
      final List<Map<String, Object?>> found =
          await LocalDaos.defectTickets.listByQuestionLocalId(db, questionId);
      expect(found, hasLength(1));
      expect(found.single[Col.localId], created.ticketLocalId);
      final QuestionSnapshotRow? snap =
          await LocalDaos.defectTickets.readSnapshot(db, created.ticketLocalId);
      expect(snap!.hasSnapshot, isTrue);
      expect(snap.stem, '下列关于充分条件的说法正确的是？');

    });

    test('删题级联：countLinkedTickets 统计 + deleteQuestionsWithTickets 连子表删除', () async {
      final Database db = await openDb();
      final String profileId = await seedProfile(db);
      const String q1 = 'cascade-q-1';
      const String q2 = 'cascade-q-2';
      await seedQuestion(db, localId: q1);
      await seedQuestion(db, localId: q2);

      // q1 建两张缺陷单（含 actions/verifications 子表），q2 不关联。
      final WriteQueueResult a = await WriteQueue.enqueueCreateDefect(
        userId: kDemoUserId, examProfileId: profileId, qType: 'single',
        errorCause: '概念混淆', errorLayer: '概念不清', questionId: q1,
        actions: <String>['画草图'],
      );
      final WriteQueueResult b = await WriteQueue.enqueueCreateDefect(
        userId: kDemoUserId, examProfileId: profileId, qType: 'single',
        errorCause: '公式记错', errorLayer: '记忆', questionId: q1,
      );
      // 建单时已归因（status=ANALYZED），无需再 enqueueAnalyze。
      // 找一条动作行拿 actionId 验证子表也会被级联清理。
      final List<Map<String, Object?>> actionRows =
          await LocalDaos.actions.listByTicket(db, a.ticketLocalId);
      expect(actionRows, isNotEmpty, reason: '建单应落一条动作行');
      final String actionId = actionRows.first[Col.localId] as String;
      await WriteQueue.enqueueMarkAction(
        ticketId: a.ticketLocalId, actionId: actionId, done: true,
      );
      final Map<String, int> counts =
          await countLinkedTickets(db, <String>[q1, q2]);
      expect(counts[q1], 2, reason: 'q1 关联两张缺陷单');
      expect(counts.containsKey(q2), isFalse, reason: 'q2 无关联不应出现在 map');

      // 删 q1：级联删除两张缺陷单及 actions/verifications，q2 不动。
      final int cascaded = await db.transaction<int>((DatabaseExecutor txn) async {
        return deleteQuestionsWithTickets(
          txn,
          <String>[q1],
          archiveQuestion: (String id) async {
            await const QuestionDao().archive(txn, id);
          },
        );
      });
      expect(cascaded, 2);
      expect(
        await LocalDaos.defectTickets.listByQuestionLocalId(db, q1),
        isEmpty,
        reason: '关联缺陷单应被物理删除',
      );
      expect(await LocalDaos.actions.listByTicket(db, a.ticketLocalId), isEmpty);
      expect(await LocalDaos.verifications.listByTicket(db, a.ticketLocalId), isEmpty);
      expect(await LocalDaos.defectTickets.getByLocalId(db, b.ticketLocalId), isNull);
      // q2 的题还在（软删只作用于 q1）。
      final LocalQuestion? q2row = await const QuestionDao().getByIdentity(db, q2);
      expect(q2row, isNotNull);
      expect(q2row!.deletedAt, isNull);
      await expectFullyLocal(db);
    });
  });

  group('批次2：多对多关联题目', () {
    test('建单写 defect_questions 一行 + loadDefectTicketById 读回 linkedQuestions', () async {
      final Database db = await openDb();
      final String profileId = await seedProfile(db);
      await seedQuestion(db, localId: 'link-q-1', serverId: 'link-q-1-srv');

      final WriteQueueResult created = await WriteQueue.enqueueCreateDefect(
        userId: kDemoUserId, examProfileId: profileId, qType: 'single',
        errorCause: '关联题验证', questionId: 'link-q-1-srv',
      );

      // 批次2d：建单时同步写一行关联表（走 server_id 解析成 local_id）。
      final List<LocalDefectQuestion> links =
          await const DefectQuestionsDao().listByTicket(db, created.ticketLocalId);
      expect(links, hasLength(1), reason: '建单应写一行 defect_questions');
      expect(links.first.questionLocalId, 'link-q-1');
      expect(links.first.sort, 0);

      // 读路径：按 server_id 取详情也能拿到关联题。
      final DefectTicket? ticket =
          await loadDefectTicketById(kDemoUserId, created.ticketLocalId);
      expect(ticket, isNotNull);
      expect(ticket!.linkedQuestions, hasLength(1));
      expect(ticket.linkedQuestions.first.stem, contains('充分条件'));
      expect(ticket.linkedQuestions.first.type, 'choice');
      await expectFullyLocal(db);
    });

    test('多题关联：insert 3 道 → reorder → 取消一道 → 剩 2 道且 sort 连续', () async {
      final Database db = await openDb();
      final String profileId = await seedProfile(db);
      for (int i = 1; i <= 3; i++) {
        await seedQuestion(db, localId: 'multi-q-$i', stem: '第 $i 题', answer: '$i');
      }
      final WriteQueueResult created = await WriteQueue.enqueueCreateDefect(
        userId: kDemoUserId, examProfileId: profileId, qType: 'single',
        errorCause: '多题关联',
      );
      const DefectQuestionsDao dao = DefectQuestionsDao();

      // 建单没传题 → 关联表为空；手动插 3 道。
      expect(await dao.listByTicket(db, created.ticketLocalId), isEmpty);
      for (int i = 0; i < 3; i++) {
        expect(
          await dao.insert(db, created.ticketLocalId, 'multi-q-${i + 1}', i),
          1,
        );
      }
      expect(await dao.listByTicket(db, created.ticketLocalId), hasLength(3));

      // 重排：按 3→1→2 顺序写回。
      await dao.reorder(db, created.ticketLocalId,
          <String>['multi-q-3', 'multi-q-1', 'multi-q-2']);
      List<LocalDefectQuestion> ordered =
          await dao.listByTicket(db, created.ticketLocalId);
      expect(ordered.map((LocalDefectQuestion l) => l.questionLocalId).toList(),
          <String>['multi-q-3', 'multi-q-1', 'multi-q-2']);
      expect(ordered.map((LocalDefectQuestion l) => l.sort).toList(),
          <int>[0, 1, 2]);

      // 取消一道后剩 2 道。
      expect(
        await dao.deleteByTicketAndQuestion(db, created.ticketLocalId, 'multi-q-1'),
        1,
      );
      ordered = await dao.listByTicket(db, created.ticketLocalId);
      expect(ordered, hasLength(2));
      expect(ordered.map((LocalDefectQuestion l) => l.questionLocalId),
          isNot(contains('multi-q-1')));
      await expectFullyLocal(db);
    });

    test('删题级联走 defect_questions 路径：老单无 question_local_id 列也能删关联单', () async {
      final Database db = await openDb();
      final String profileId = await seedProfile(db);
      const String q = 'linkpath-q';
      await seedQuestion(db, localId: q);

      // 建单不带题 → question_local_id 为空，随后手动建关联行。
      final WriteQueueResult created = await WriteQueue.enqueueCreateDefect(
        userId: kDemoUserId, examProfileId: profileId, qType: 'single',
        errorCause: '删题走关联表',
      );
      await const DefectQuestionsDao().insert(db, created.ticketLocalId, q, 0);

      final Map<String, int> counts = await countLinkedTickets(db, <String>[q]);
      expect(counts[q], 1, reason: '关联表路径也应计入统计');

      final int cascaded = await db.transaction<int>((DatabaseExecutor txn) async {
        return deleteQuestionsWithTickets(
          txn,
          <String>[q],
          archiveQuestion: (String id) async {
            await const QuestionDao().archive(txn, id);
          },
        );
      });
      expect(cascaded, 1);
      expect(
        await const DefectQuestionsDao().listByTicket(db, created.ticketLocalId),
        isEmpty,
        reason: '关联行应被删除',
      );
      expect(
        await LocalDaos.defectTickets.getByLocalId(db, created.ticketLocalId),
        isNull,
        reason: '缺陷单应被物理删除',
      );
      await expectFullyLocal(db);
    });
  });

}