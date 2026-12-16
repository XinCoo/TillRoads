// 批次 1（第二轮补漏）验收：schema v6 的 defect_questions 表 + DAO CRUD +
// 唯一索引 + 迁移幂等。与 defect_local_v5_test.dart 同口径（sqflite_common_ffi
// 临时库文件，每用例独立目录）。

import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:sqflite/sqflite.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:tillroad_app/logging/app_logger.dart';
import 'package:tillroad_app/local/local.dart';

void main() {
  setUpAll(() {
    sqfliteFfiInit();
    LocalDb.debugFactoryOverride = databaseFactoryFfi;
  });

  late Directory tempDir;
  late String dbPath;

  setUp(() async {
    tempDir = await Directory.systemTemp.createTemp('tillroad_dq_test_');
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

  const DefectQuestionsDao dao = DefectQuestionsDao();

  group('v6 schema', () {
    test('kLocalSchemaVersion=8 且新表/索引齐全', () async {
      final Database db = await openDb();
      expect(kLocalSchemaVersion, 8);

      final List<Map<String, Object?>> cols =
          await db.rawQuery('PRAGMA table_info(defect_questions)');
      final Set<String> names =
          cols.map((Map<String, Object?> c) => c['name']! as String).toSet();
      expect(
        names,
        containsAll(<String>[
          'local_id',
          'defect_ticket_local_id',
          'question_local_id',
          'sort',
          'created_at',
          'updated_at',
          'version',
        ]),
      );

      final LocalDbInventory inv = await LocalDb.instance.inspect();
      expect(inv.missingTables, isEmpty);
      expect(inv.missingIndexes, isEmpty);
      for (final String name in <String>[
        'ux_dq_ticket_question',
        'idx_dq_ticket',
        'idx_dq_question',
      ]) {
        expect(inv.indexes, contains(name));
      }
      expect(kLocalTableNames, contains('defect_questions'));
      expect(kLocalTableNames.length, 17);
    });

    test('onUpgrade v5→v6 幂等：重复跑建表语句不报错', () async {
      final Database db = await openDb();
      // onCreate 已经跑过一遍；再逐条执行（模拟 from<6 分支重放）应全部安全。
      for (final String statement in kLocalDefectQuestionsSchemaStatements) {
        await db.execute(statement);
      }
      final List<Map<String, Object?>> rows = await db.rawQuery(
        "SELECT count(*) AS c FROM defect_questions",
      );
      expect(rows.first['c'], 0);
    });
  });

  group('DAO CRUD', () {
    test('insert/list/reorder/delete 全链路', () async {
      final Database db = await openDb();
      await dao.insert(db, 'ticket-1', 'q-a', 0);
      await dao.insert(db, 'ticket-1', 'q-b', 1);
      await dao.insert(db, 'ticket-1', 'q-c', 2);
      await dao.insert(db, 'ticket-2', 'q-a', 0);

      final List<LocalDefectQuestion> rows =
          await dao.listByTicket(db, 'ticket-1');
      expect(rows.length, 3);
      expect(rows.map((LocalDefectQuestion r) => r.questionLocalId).toList(),
          <String>['q-a', 'q-b', 'q-c']);
      expect(rows.map((LocalDefectQuestion r) => r.sort).toList(),
          <int>[0, 1, 2]);

      // 反查：q-a 关联了 ticket-1 与 ticket-2 两张单。
      expect(await dao.listByQuestion(db, 'q-a'),
          containsAll(<String>['ticket-1', 'ticket-2']));

      // 取消关联。
      expect(await dao.deleteByTicketAndQuestion(db, 'ticket-1', 'q-b'), 1);
      expect((await dao.listByTicket(db, 'ticket-1')).length, 2);

      // 重排：目标全集 [q-c, q-a]，q-b 已不在列表里。
      final int written = await dao.reorder(
        db,
        'ticket-1',
        <String>['q-c', 'q-a'],
      );
      expect(written, 2);
      expect(
        (await dao.listByTicket(db, 'ticket-1'))
            .map((LocalDefectQuestion r) => r.questionLocalId)
            .toList(),
        <String>['q-c', 'q-a'],
      );

      // 删单级联：只删 ticket-1 的关联，ticket-2 的不动。
      expect(await dao.deleteByTicket(db, 'ticket-1'), 2);
      expect(await dao.listByTicket(db, 'ticket-1'), isEmpty);
      expect((await dao.listByTicket(db, 'ticket-2')).length, 1);

      // 删题级联：q-a 在 ticket-2 的关联行被清掉。
      expect(await dao.deleteByQuestion(db, 'q-a'), 1);
      expect(await dao.listByTicket(db, 'ticket-2'), isEmpty);
    });

    test('唯一索引：同一单重复关联同题被忽略', () async {
      final Database db = await openDb();
      expect(await dao.insert(db, 'ticket-1', 'q-a', 0), 1);
      expect(await dao.insert(db, 'ticket-1', 'q-a', 1), 0);
      expect((await dao.listByTicket(db, 'ticket-1')).length, 1);
    });
  });

  group('批次3：关联链路日志', () {
    test('insert 成功/重复均在 AppLogger 留下 LOCAL 日志', () async {
      final Database db = await openDb();
      final int before = AppLogger.instance.entries.length;
      expect(await dao.insert(db, 't-inc-1', 'q-inc-a', 0), 1);
      expect(await dao.insert(db, 't-inc-1', 'q-inc-a', 1), 0);
      final List<String> newLines = AppLogger.instance.entries
          .skip(before)
          .map((LogEntry e) => '${e.tag}|${e.message}')
          .where((String s) => s.startsWith('LOCAL|defect_questions insert'))
          .toList();
      expect(newLines.length, 2);
      expect(newLines[0], contains('ticket=t-inc-1'));
      expect(newLines[0], contains('question=q-inc-a'));
      expect(newLines[0], contains('result=1'));
      expect(newLines[1], contains('result=0'));
    });
  });
}
