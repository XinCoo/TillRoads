// 批次 1（第二轮缺陷单本地化）验收：schema v5 迁移 + 快照读写 + 反查。
//
// 与 local_db_test.dart 同口径：用 sqflite_common_ffi 在宿主起一个临时库文件，
// 每个用例独立目录，避免单例残留连接串扰。

import 'dart:convert';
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
    tempDir = await Directory.systemTemp.createTemp('tillroad_v5_test_');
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

  Future<void> seedQuestion(Database db, String localId) {
    return db.insert('questions', <String, Object?>{
      'local_id': localId,
      'user_id': 'u-1',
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

  Future<void> seedTicket(Database db, String localId) {
    return LocalDaos.defectTickets.insert(db, <String, Object?>{
      'local_id': localId,
      'user_id': 'u-1',
      'status': 'DRAFT',
      'created_at': '2026-12-15T00:00:00.000Z',
      'updated_at': '2026-12-15T00:00:00.000Z',
    });
  }

  group('批次1 schema v5', () {
    test('新建库版本号=5 且五列 + 索引齐全', () async {
      final Database db = await openDb();
      expect(kLocalSchemaVersion, 5);

      final List<Map<String, Object?>> cols =
          await db.rawQuery('PRAGMA table_info(defect_tickets)');
      final Set<String> names =
          cols.map((Map<String, Object?> c) => c['name']! as String).toSet();
      expect(
        names,
        containsAll(<String>[
          'question_local_id',
          'stem_snapshot',
          'options_snapshot',
          'answer_snapshot',
          'question_type_snapshot',
        ]),
      );

      final LocalDbInventory inv = await LocalDb.instance.inspect();
      expect(inv.indexes, contains('idx_dt_question_local'));
      expect(inv.missingIndexes, isEmpty);
      expect(inv.missingTables, isEmpty);
    });

    test('v4 老库升级到 v5：补列且不丢原有数据', () async {
      // 1) 先建一个 v4 形态的库（只有旧列），并写一行数据。
      final Database old = await databaseFactoryFfi.openDatabase(
        dbPath,
        options: OpenDatabaseOptions(version: 4, onCreate: (Database d, int v) async {
          await d.execute('''
            CREATE TABLE defect_tickets (
              local_id TEXT PRIMARY KEY,
              server_id TEXT,
              sync_state INTEGER NOT NULL DEFAULT 0,
              user_id TEXT NOT NULL,
              exam_profile_id TEXT,
              knowledge_node_id TEXT,
              question_id TEXT,
              q_type TEXT,
              error_layer TEXT,
              error_cause TEXT,
              custom_reason TEXT,
              priority TEXT,
              status TEXT NOT NULL DEFAULT 'DRAFT',
              verification_round INTEGER NOT NULL DEFAULT 1,
              reopen_count INTEGER NOT NULL DEFAULT 0,
              reopen_reason TEXT,
              closed_at TEXT,
              created_at TEXT,
              updated_at TEXT,
              version INTEGER NOT NULL DEFAULT 1
            )
          ''');
          await d.execute('CREATE TABLE local_meta (key TEXT PRIMARY KEY, value TEXT)');
          await d.execute('''CREATE TABLE actions (
              local_id TEXT PRIMARY KEY, server_id TEXT,
              sync_state INTEGER NOT NULL DEFAULT 0,
              defect_ticket_local_id TEXT NOT NULL, content TEXT NOT NULL,
              done INTEGER NOT NULL DEFAULT 0, due TEXT, created_at TEXT,
              updated_at TEXT, version INTEGER NOT NULL DEFAULT 1)''');
          await d.execute('''CREATE TABLE verifications (
              local_id TEXT PRIMARY KEY, server_id TEXT,
              sync_state INTEGER NOT NULL DEFAULT 0,
              defect_ticket_local_id TEXT NOT NULL, stage TEXT NOT NULL,
              round INTEGER NOT NULL DEFAULT 1, verify_type TEXT,
              question_id TEXT, result TEXT NOT NULL DEFAULT 'pending',
              evidence TEXT, verified_at TEXT, created_at TEXT,
              version INTEGER NOT NULL DEFAULT 1)''');
          await d.insert('defect_tickets', <String, Object?>{
            'local_id': 'dt-old',
            'user_id': 'u-1',
            'status': 'ANALYZED',
          });
        }),
      );
      await old.close();

      // 注意：这里不通过 LocalDb.instance 打开 v4 库，而是要显式声明测试路径
      // 并让 LocalDb 走 onUpgrade。因为 old 已经关闭，LocalDb 会重新打开同一文件。
      final Database upgraded = await openDb();
      final List<Map<String, Object?>> cols =
          await upgraded.rawQuery('PRAGMA table_info(defect_tickets)');
      final Set<String> names =
          cols.map((Map<String, Object?> c) => c['name']! as String).toSet();
      expect(
        names,
        containsAll(<String>[
          'question_local_id',
          'stem_snapshot',
          'options_snapshot',
          'answer_snapshot',
          'question_type_snapshot',
        ]),
      );
      final Map<String, Object?>? oldRow =
          await LocalDaos.defectTickets.getByPk(upgraded, 'dt-old');
      expect(oldRow, isNotNull, reason: '升级不能丢数据');
      expect(oldRow!['status'], 'ANALYZED');

      // 关掉再开一次（版本已是 5，不会重跑迁移）——不应报重复列。
      await LocalDb.instance.close();
      final Database reopened = await openDb();
      expect(
        (await reopened.rawQuery('PRAGMA table_info(defect_tickets)')).length,
        cols.length,
      );
    });
  });

  group('批次1 快照工具', () {
    test('buildQuestionSnapshot 从本地题读题面，写快照后可 readSnapshot 取回', () async {
      final Database db = await openDb();
      await seedQuestion(db, 'q-1');
      await seedTicket(db, 'dt-1');

      final QuestionSnapshot? snap = await buildQuestionSnapshot(db, 'q-1');
      expect(snap, isNotNull);
      expect(snap!.stem, contains('充分条件'));
      expect(snap.answer, 'A');
      expect(snap.questionType, 'choice');
      expect(snap.parsedOptions.length, 2);

      expect(await writeQuestionSnapshot(db, 'dt-1', snap), 1);

      final QuestionSnapshotRow? row =
          await LocalDaos.defectTickets.readSnapshot(db, 'dt-1');
      expect(row, isNotNull);
      expect(row!.hasSnapshot, isTrue);
      expect(row.questionLocalId, 'q-1');
      expect(row.stem, snap.stem);
      expect(row.options, snap.options);
      expect(row.answer, 'A');
      expect(row.questionType, 'choice');

      final QuestionSnapshot? restored = snapshotFromRow(row);
      expect(restored, isNotNull);
      expect(restored!.questionLocalId, 'q-1');
      expect(restored.parsedOptions.length, 2);
    });

    test('buildQuestionSnapshot 题目不存在返回 null；旧行 readSnapshot 为空快照', () async {
      final Database db = await openDb();
      await seedTicket(db, 'dt-old');

      expect(await buildQuestionSnapshot(db, 'q-missing'), isNull);
      final QuestionSnapshotRow? row =
          await LocalDaos.defectTickets.readSnapshot(db, 'dt-old');
      expect(row, isNotNull);
      expect(row!.hasSnapshot, isFalse);
      expect(snapshotFromRow(row), isNull);
    });

    test('listByQuestionLocalId 命中/空', () async {
      final Database db = await openDb();
      await seedQuestion(db, 'q-1');
      await seedTicket(db, 'dt-1');
      await seedTicket(db, 'dt-2');
      await db.update(
        'defect_tickets',
        <String, Object?>{'question_local_id': 'q-1'},
        where: 'local_id = ?',
        whereArgs: <Object?>['dt-1'],
      );

      final List<Map<String, Object?>> hit =
          await LocalDaos.defectTickets.listByQuestionLocalId(db, 'q-1');
      expect(hit.length, 1);
      expect(hit.first['local_id'], 'dt-1');
      expect(
        await LocalDaos.defectTickets.listByQuestionLocalId(db, 'q-none'),
        isEmpty,
      );
    });
  });
}
