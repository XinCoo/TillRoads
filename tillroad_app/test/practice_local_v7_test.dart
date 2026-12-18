// 阶段2a（全新库口径）验收：v7 practice_sessions / attempts 两张本地表 +
// questions.mastery 三态读写 + v4→v9 一次性全表重建（数据清零 + 日志）。
//
// 与 local_db_test.dart / defect_local_v5_test.dart 同口径：sqflite_common_ffi
// 在宿主起一个临时库文件，每个用例独立目录，避免单例残留连接串扰。
//
// 注意：本轮只测本地表 —— 不做拉回/合并/幂等迁移（用户已确认放弃存量），
// 云依赖的删除留到阶段3。

import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:tillroad_app/local/local.dart';
import 'package:tillroad_app/logging/app_logger.dart';

void main() {
  setUpAll(() {
    sqfliteFfiInit();
    LocalDb.debugFactoryOverride = databaseFactoryFfi;
  });

  late Directory tempDir;
  late String dbPath;

  setUp(() async {
    tempDir = await Directory.systemTemp.createTemp('tillroad_v7_test_');
    dbPath = p.join(tempDir.path, 'test.db');
    LocalDb.debugPathOverride = dbPath;
    await LocalDb.instance.close();
    AppLogger.instance.clearMemory();
  });

  tearDown(() async {
    await LocalDb.instance.close();
    LocalDb.debugPathOverride = null;
    if (tempDir.existsSync()) tempDir.deleteSync(recursive: true);
  });

  Future<Database> openDb() => LocalDb.instance.database;

  Future<void> seedQuestion(Database db, String localId, String userId) {
    return db.insert('questions', <String, Object?>{
      'local_id': localId,
      'user_id': userId,
      'type': 'choice',
      'stem': '下列关于充分条件的说法正确的是？',
      'options': jsonEncode(<Map<String, Object?>>[
        <String, Object?>{'key': 'A', 'text': '甲是乙的充分条件'},
        <String, Object?>{'key': 'B', 'text': '甲是乙的必要条件'},
      ]),
      'answer': 'A',
      'content_hash': 'hash-$localId',
      'created_at': '2026-12-15T00:00:00.000Z',
      'updated_at': '2026-12-15T00:00:00.000Z',
    });
  }

  Map<String, Object?> sessionRow(
    String localId,
    String userId, {
    String createdAt = '2026-12-15T00:00:00.000Z',
  }) =>
      <String, Object?>{
        'local_id': localId,
        'user_id': userId,
        'subject_id': 'subject-math',
        'total': 10,
        'correct': 8,
        'wrong': 2,
        'accuracy': 0.8,
        'created_at': createdAt,
        'updated_at': createdAt,
      };

  Map<String, Object?> attemptRow(
    String localId,
    String userId,
    String questionId,
    String sessionId, {
    String createdAt = '2026-12-15T00:00:00.000Z',
  }) =>
      <String, Object?>{
        'local_id': localId,
        'user_id': userId,
        'question_id': questionId,
        'session_id': sessionId,
        'is_correct': 1,
        'duration_ms': 4200,
        'answer_text': 'A',
        'created_at': createdAt,
        'updated_at': createdAt,
      };

  group('v7 schema 清单', () {
    test('kLocalSchemaVersion=9，新表/索引在清单里，questions.mastery 列存在',
        () async {
      final Database db = await openDb();
      expect(kLocalSchemaVersion, 9);
      expect(kLocalTableNames, containsAll(<String>['practice_sessions', 'attempts']));
      expect(
        kLocalIndexNames,
        containsAll(<String>[
          'uq_ps_server',
          'idx_ps_user',
          'uq_attempt_server',
          'idx_attempt_user',
          'idx_attempt_q',
          'idx_attempt_session',
        ]),
      );
      final LocalDbInventory inv = await LocalDb.instance.inspect();
      expect(inv.missingTables, isEmpty);
      expect(inv.missingIndexes, isEmpty);

      final List<Map<String, Object?>> questionCols =
          await db.rawQuery('PRAGMA table_info(questions)');
      expect(
        questionCols.map((Map<String, Object?> c) => c['name']).toList(),
        contains('mastery'),
      );
    });
  });

  group('practice_sessions DAO', () {
    test('CRUD + 按 user 过滤（另一个用户的会话不可见）', () async {
      final Database db = await openDb();
      const PracticeSessionsDao dao = LocalDaos.practiceSessions;

      expect(await dao.insert(db, sessionRow('ps-1', 'u-1')), 1);
      await dao.insert(db, sessionRow('ps-2', 'u-2'));
      await dao.insert(
        db,
        sessionRow('ps-3', 'u-1', createdAt: '2026-12-16T00:00:00.000Z'),
      );
      expect(await dao.count(db), 3);

      final Map<String, Object?>? one = await dao.getByPk(db, 'ps-1');
      expect(one, isNotNull);
      expect(one!['subject_id'], 'subject-math');
      expect(one['accuracy'], 0.8);

      expect(await dao.update(db, 'ps-1', <String, Object?>{'correct': 9}), 1);
      expect((await dao.getByPk(db, 'ps-1'))!['correct'], 9);

      final List<Map<String, Object?>> mine = await dao.listByUser(db, 'u-1');
      expect(mine.length, 2);
      // 新的在前
      expect(mine.first['local_id'], 'ps-3');
      expect(await dao.listByUser(db, 'u-2').then((r) => r.length), 1);
      expect(await dao.listByUser(db, 'u-3'), isEmpty);

      // 分页只作用在过滤之后
      final List<Map<String, Object?>> page =
          await dao.listByUser(db, 'u-1', limit: 1, offset: 1);
      expect(page.length, 1);
      expect(page.first['local_id'], 'ps-1');

      expect(await dao.delete(db, 'ps-1'), 1);
      expect(await dao.getByPk(db, 'ps-1'), isNull);
      expect(await dao.count(db), 2);
    });
  });

  group('attempts DAO', () {
    test('CRUD + 按 user / 按 session 过滤 + 删会话', () async {
      final Database db = await openDb();
      const AttemptsDao dao = LocalDaos.attempts;

      await dao.insert(db, attemptRow('a-1', 'u-1', 'q-1', 'ps-1'));
      await dao.insert(db, attemptRow('a-2', 'u-1', 'q-2', 'ps-1',
          createdAt: '2026-12-15T00:00:01.000Z'));
      await dao.insert(db, attemptRow('a-3', 'u-1', 'q-3', 'ps-2',
          createdAt: '2026-12-15T00:00:02.000Z'));
      await dao.insert(db, attemptRow('a-4', 'u-2', 'q-4', 'ps-2'));
      expect(await dao.count(db), 4);

      expect((await dao.getByPk(db, 'a-1'))!['is_correct'], 1);
      expect(await dao.update(db, 'a-1', <String, Object?>{'duration_ms': 9999}), 1);
      expect((await dao.getByPk(db, 'a-1'))!['duration_ms'], 9999);

      final List<Map<String, Object?>> mine = await dao.listByUser(db, 'u-1');
      expect(mine.length, 3);
      // created_at DESC
      expect(mine.first['local_id'], 'a-3');
      expect(await dao.listByUser(db, 'u-2').then((r) => r.length), 1);
      expect(await dao.listByUser(db, 'u-9'), isEmpty);

      // 会话内按答题顺序（created_at ASC）
      final List<Map<String, Object?>> inSession =
          await dao.listBySession(db, 'ps-1');
      expect(inSession.map((Map<String, Object?> r) => r['local_id']),
          <String>['a-1', 'a-2']);

      expect(await dao.deleteBySession(db, 'ps-1'), 2);
      expect(await dao.listBySession(db, 'ps-1'), isEmpty);
      expect(await dao.count(db), 2);
      expect((await dao.getByPk(db, 'a-3'))!['local_id'], 'a-3');
      expect((await dao.getByPk(db, 'a-4'))!['local_id'], 'a-4');
    });
  });

  group('questions.mastery 三态读写', () {
    test('null → 已掌握 → 未掌握 → null，且按掌握度列表只返回本用户', () async {
      final Database db = await openDb();
      const QuestionDao dao = LocalDaos.questions;
      await seedQuestion(db, 'q-1', 'u-1');
      await seedQuestion(db, 'q-2', 'u-1');
      await seedQuestion(db, 'q-3', 'u-2');

      // 初始未标记
      expect(await dao.getMastery(db, 'q-1'), isNull);
      expect((await dao.listByMastery(db, 'u-1', null)).length, 2);

      expect(await dao.setMastery(db, 'q-1', true), 1);
      expect(await dao.getMastery(db, 'q-1'), true);
      expect(
        (await dao.listByMastery(db, 'u-1', true))
            .map((LocalQuestion q) => q.localId),
        <String>['q-1'],
      );
      expect((await dao.listByMastery(db, 'u-1', null)).length, 1);
      expect((await dao.listByMastery(db, 'u-2', true)), isEmpty);

      expect(await dao.setMastery(db, 'q-1', false), 1);
      expect(await dao.getMastery(db, 'q-1'), false);
      expect((await dao.listByMastery(db, 'u-1', false)).length, 1);
      expect((await dao.listByMastery(db, 'u-1', true)), isEmpty);

      expect(await dao.setMastery(db, 'q-1', null), 1);
      expect(await dao.getMastery(db, 'q-1'), isNull);
      expect((await dao.listByMastery(db, 'u-1', null)).length, 2);

      // 不存在的题 id：更新 0 行、读 null
      expect(await dao.setMastery(db, 'not-exist', true), 0);
      expect(await dao.getMastery(db, 'not-exist'), isNull);
    });
  });

  group('v4 → v9 一次性全表重建', () {
    test('旧表全清、新表齐全、日志记录「本地库重建 v4→v9（全新口径）」',
        () async {
      // 1) 先建一个 v4 形态库，写入旧数据 + 旧表。
      final Database old = await databaseFactoryFfi.openDatabase(
        dbPath,
        options: OpenDatabaseOptions(version: 4, onCreate: (Database d, int v) async {
          await d.execute('''
            CREATE TABLE defect_tickets (
              local_id TEXT PRIMARY KEY, user_id TEXT NOT NULL,
              status TEXT NOT NULL DEFAULT 'DRAFT', version INTEGER NOT NULL DEFAULT 1
            )
          ''');
          await d.execute('CREATE TABLE local_meta (key TEXT PRIMARY KEY, value TEXT)');
          await d.insert('defect_tickets', <String, Object?>{
            'local_id': 'dt-old',
            'user_id': 'u-1',
            'status': 'ANALYZED',
          });
        }),
      );
      await old.close();
      expect(
        AppLogger.instance.entries.any((LogEntry e) =>
            e.message.contains('本地库重建')),
        isFalse,
        reason: '重建尚未发生，日志不应提前出现',
      );

      // 2) LocalDb 以 v9 打开 → onUpgrade from=4 <9 走全表重建。
      final Database upgraded = await openDb();
      final LocalDbInventory inv = await LocalDb.instance.inspect();
      expect(inv.missingTables, isEmpty, reason: 'v9 全表必须齐全');
      expect(inv.missingIndexes, isEmpty);
      expect(inv.tables, containsAll(<String>['practice_sessions', 'attempts']));

      // 旧数据清零：旧行消失，且没有任何旧表残留
      expect(
        await LocalDaos.defectTickets.getByPk(upgraded, 'dt-old'),
        isNull,
      );
      expect(await LocalDaos.attempts.count(upgraded), 0);
      expect(await LocalDaos.practiceSessions.count(upgraded), 0);

      // 日志：恰好一条、级别 info、tag LOCAL、文案精确
      final List<LogEntry> rebuildLogs = AppLogger.instance.entries
          .where((LogEntry e) => e.message.contains('本地库重建'))
          .toList();
      expect(rebuildLogs.length, 1);
      expect(rebuildLogs.first.level, LogLevel.info);
      expect(rebuildLogs.first.tag, 'LOCAL');
      expect(rebuildLogs.first.message, '本地库重建 v4→v9（全新口径）');

      // 3) 关掉重开（已 v9）→ 不重跑重建、日志不再新增。
      await LocalDb.instance.close();
      await openDb();
      expect(
        AppLogger.instance.entries
            .where((LogEntry e) => e.message.contains('本地库重建'))
            .length,
        1,
      );
    });

    test('重建后 questions.mastery 列可用（老库无此列）', () async {
      final Database old = await databaseFactoryFfi.openDatabase(
        dbPath,
        options: OpenDatabaseOptions(version: 5, onCreate: (Database d, int v) async {
          await d.execute('CREATE TABLE local_meta (key TEXT PRIMARY KEY, value TEXT)');
        }),
      );
      await old.close();

      final Database db = await openDb();
      final LocalDbInventory inv = await LocalDb.instance.inspect();
      expect(inv.tables, containsAll(<String>['questions', 'attempts']));
      await seedQuestion(db, 'q-new', 'u-1');
      const QuestionDao dao = LocalDaos.questions;
      await dao.setMastery(db, 'q-new', true);
      expect(await dao.getMastery(db, 'q-new'), true);
      expect(
        AppLogger.instance.entries
            .where((LogEntry e) => e.message == '本地库重建 v5→v9（全新口径）')
            .length,
        1,
      );
    });
  });
}
