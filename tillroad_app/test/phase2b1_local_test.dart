// 阶段2b-1：根治「题库管理出现其他账户题目」+「创建考点/科目导入页看不到」。
//
// 真 SQLite（ffi）+ 真 DAO/查询函数，覆盖五条修复：
//   F1 新建考点写本地 → 导入页可见（wire id ↔ local id 解析）；
//   F2 科目缓存按 kLocalDataRevision 失效 → 新建科目立即可见；
//   F3 first_fill 不再写 questions（见 first_fill_question_test.dart）；
//   F4 getByHashRaw 带 user_id 边界 → 跨用户同 hash 不误判；
//   F5 v7 → v8 一次性清空 questions、保留科目/考点/档案。

import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:tillroad_app/config/api_config.dart' show initializeApiToken;
import 'package:tillroad_app/config/local_config.dart' show kLocalDbReady;
import 'package:tillroad_app/local/dao/dao_base.dart'
    show Col, SyncState, nowIso;
import 'package:tillroad_app/local/dao/question_dao.dart';
import 'package:tillroad_app/local/first_fill.dart' show kLocalDataRevision;
import 'package:tillroad_app/local/local_db.dart';
import 'package:tillroad_app/local/local_schema.dart'
    show kLocalSchemaStatements;
import 'package:tillroad_app/local/local_practice.dart'
    show loadPracticeSubjects;
import 'package:tillroad_app/local/local_queries.dart'
    show loadKnowledgeNodes, syncCreatedKnowledgeNodeLocally;
import 'package:tillroad_app/pages/question_import_page.dart'
    show loadImportSubjectOptions;

void main() {
  setUpAll(() {
    sqfliteFfiInit();
    LocalDb.debugFactoryOverride = databaseFactoryFfi;
    SharedPreferences.setMockInitialValues(<String, Object>{
      'api_token': 'phase2b1-token',
    });
  });

  late Directory tempDir;
  late String dbPath;

  setUp(() async {
    await initializeApiToken();
    tempDir = await Directory.systemTemp.createTemp('tillroad_phase2b1_');
    dbPath = p.join(tempDir.path, 'test.db');
    LocalDb.debugPathOverride = dbPath;
    await LocalDb.instance.close();
    kLocalDbReady = true;
    kLocalDataRevision.value++; // 每个用例开头让导入页缓存失效。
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

  Future<void> seedProfile(Database db, {String localId = 'ep-local'}) =>
      db.insert('exam_profiles', <String, Object?>{
        Col.localId: localId,
        Col.serverId: 'ep-wire',
        Col.syncState: SyncState.synced,
        'user_id': 'u-1',
        'target_label': '目标',
        'created_at': nowIso(),
        'updated_at': nowIso(),
      });

  Future<void> seedSubject(
    Database db,
    String name, {
    required String localId,
    String? serverId,
    String profileId = 'ep-local',
  }) => db.insert('subjects', <String, Object?>{
    Col.localId: localId,
    Col.serverId: serverId,
    Col.syncState: serverId == null
        ? SyncState.pendingCreate
        : SyncState.synced,
    'exam_profile_id': profileId,
    'name': name,
    'kind': 'chapter',
    'created_at': nowIso(),
    'updated_at': nowIso(),
  });

  LocalQuestion question({
    required String localId,
    required String userId,
    required String hash,
    String? serverId,
  }) => LocalQuestion(
    localId: localId,
    serverId: serverId,
    userId: userId,
    type: 'choice',
    stem: '同一道题',
    options: const <LocalQuestionOption>[],
    answer: 'A',
    contentHash: hash,
    createdAt: nowIso(),
    updatedAt: nowIso(),
  );

  group('F1 考点创建写本地', () {
    test('新建考点写入本地表，导入页 loadKnowledgeNodes 可见', () async {
      final Database db = await openDb();
      await seedProfile(db);
      await seedSubject(db, '数学', localId: 'sub-local', serverId: 'sub-wire');
      final int revisionBefore = kLocalDataRevision.value;

      await syncCreatedKnowledgeNodeLocally(
        db,
        subjectId: 'sub-wire', // 云端 wire id
        title: '函数单调性',
        freqTag: 'high',
        weight: 0.4,
        parentId: null,
        raw: <String, Object?>{'id': 'kn-wire'},
      );

      expect(kLocalDataRevision.value, revisionBefore + 1);
      final List<Map<String, Object?>> rows = await db.query('knowledge_nodes');
      expect(rows, hasLength(1));
      expect(rows.first[Col.localId], 'kn-wire');
      expect(rows.first[Col.serverId], 'kn-wire');
      expect(rows.first[Col.syncState], SyncState.synced);
      expect(rows.first['subject_id'], 'sub-local'); // 解析成 local_id
      expect(rows.first['parent_id'], isNull);

      final List<Map<String, Object?>> options = await loadKnowledgeNodes(
        'sub-wire',
      );
      expect(options, hasLength(1));
      expect(options.first['id'], 'kn-wire');
      expect(options.first['title'], '函数单调性');
    });

    test('无云端 id 时落 pendingCreate，parent wire id 解析为 local id', () async {
      final Database db = await openDb();
      await seedProfile(db);
      await seedSubject(db, '数学', localId: 'sub-local', serverId: 'sub-wire');
      await db.insert('knowledge_nodes', <String, Object?>{
        Col.localId: 'kn-parent-local',
        Col.serverId: 'kn-parent-wire',
        Col.syncState: SyncState.synced,
        'subject_id': 'sub-local',
        'title': '父考点',
        'created_at': nowIso(),
        'updated_at': nowIso(),
      });

      await syncCreatedKnowledgeNodeLocally(
        db,
        subjectId: 'sub-wire',
        title: '子考点',
        freqTag: 'mid',
        weight: null,
        parentId: 'kn-parent-wire',
        raw: <String, Object?>{'message': 'created'},
      );

      final List<Map<String, Object?>> rows = await db.query(
        'knowledge_nodes',
        where: 'title = ?',
        whereArgs: <Object?>['子考点'],
      );
      expect(rows, hasLength(1));
      expect(rows.first[Col.serverId], isNull);
      expect(rows.first[Col.syncState], SyncState.pendingCreate);
      expect(rows.first['parent_id'], 'kn-parent-local');
    });
  });

  group('F2 科目缓存失效', () {
    test('新建科目后 revision 变化，导入页科目列表立即包含新科目', () async {
      final Database db = await openDb();
      await seedProfile(db);
      await seedSubject(db, '数学', localId: 'sub-1', serverId: 'math-wire');

      final List<Map<String, Object?>> before = await loadImportSubjectOptions(
        'ep-wire',
      );
      expect(before, hasLength(1));
      expect(before.first['name'], '数学');

      await seedSubject(db, '物理', localId: 'sub-2'); // 本地新建，无 server_id
      kLocalDataRevision.value++;

      final List<Map<String, Object?>> after = await loadImportSubjectOptions(
        'ep-wire',
      );
      expect(after, hasLength(2));
      expect(after.map((Map<String, Object?> r) => r['name']), contains('物理'));
      expect(after.last['id'], 'sub-2'); // server_id 空 → wire id = local_id
    });

    test('revision 不变时命中缓存，不重复查库', () async {
      final Database db = await openDb();
      await seedProfile(db);
      await seedSubject(db, '数学', localId: 'sub-1', serverId: 'math-wire');
      final List<Map<String, Object?>> first = await loadImportSubjectOptions(
        'ep-wire',
      );
      await db.insert('subjects', <String, Object?>{
        Col.localId: 'sub-2',
        'exam_profile_id': 'ep-local',
        'name': '物理',
        'created_at': nowIso(),
      });
      final List<Map<String, Object?>> second = await loadImportSubjectOptions(
        'ep-wire',
      );
      expect(second, same(first)); // 同一缓存对象 → revision 未变直接返回
      expect(await loadPracticeSubjects('ep-wire'), hasLength(2)); // 直读库已变
    });
  });

  group('F4 查重用户边界', () {
    test('getByHashRaw 不跨用户返回同 hash 行', () async {
      final Database db = await openDb();
      const QuestionDao questions = QuestionDao();
      await questions.insertQuestion(
        db,
        question(localId: 'q-A', userId: 'user-A', hash: 'shared-hash'),
      );

      final Map<String, Object?>? forA = await questions.getByHashRaw(
        db,
        'shared-hash',
        userId: 'user-A',
      );
      expect(forA, isNotNull);
      final Map<String, Object?>? forB = await questions.getByHashRaw(
        db,
        'shared-hash',
        userId: 'user-B',
      );
      expect(forB, isNull);
    });

    test('云端 upsert 用户 B 的同 hash 题不会覆盖用户 A 的本地行', () async {
      final Database db = await openDb();
      const QuestionDao questions = QuestionDao();
      await questions.insertQuestion(
        db,
        question(
          localId: 'q-A',
          serverId: 'srv-A',
          userId: 'user-A',
          hash: 'shared-hash',
        ),
      );
      final int written = await questions.upsertCloudQuestion(
        db,
        question(
          localId: 'q-B',
          serverId: 'srv-B',
          userId: 'user-B',
          hash: 'shared-hash',
        ),
      );
      expect(written, 1);
      final List<Map<String, Object?>> rows = await db.query(
        'questions',
        orderBy: 'local_id',
      );
      expect(rows, hasLength(2));
      expect(rows.first[Col.localId], 'q-A');
      expect(rows.first['user_id'], 'user-A');
      expect(rows.first[Col.syncState], SyncState.synced); // A 行未被改写
      expect(rows.last['user_id'], 'user-B');
    });
  });

  group('F5 v7 → v8 升级清题保配置', () {
    test('旧库题库清空、科目/考点/档案保留', () async {
      // 用当前建表脚本建一个「版本号 7」的库，写入题与配置行。
      final Database old = await databaseFactoryFfi.openDatabase(
        dbPath,
        options: OpenDatabaseOptions(
          version: 7,
          onCreate: (Database d, int v) async {
            for (final String statement in kLocalSchemaStatements) {
              await d.execute(statement);
            }
          },
        ),
      );
      final String now = nowIso();
      await old.insert('exam_profiles', <String, Object?>{
        Col.localId: 'ep-local',
        Col.serverId: 'ep-wire',
        Col.syncState: SyncState.synced,
        'user_id': 'u-1',
        'created_at': now,
        'updated_at': now,
      });
      await old.insert('subjects', <String, Object?>{
        Col.localId: 'sub-local',
        Col.serverId: 'sub-wire',
        Col.syncState: SyncState.synced,
        'exam_profile_id': 'ep-local',
        'name': '数学',
        'created_at': now,
      });
      await old.insert('knowledge_nodes', <String, Object?>{
        Col.localId: 'kn-local',
        Col.serverId: 'kn-wire',
        Col.syncState: SyncState.synced,
        'subject_id': 'sub-local',
        'title': '考点',
        'created_at': now,
      });
      await old.insert(
        'questions',
        question(localId: 'q-old', userId: 'u-1', hash: 'h').toRow(),
      );
      await old.close();

      // LocalDb 以 v8 打开，触发 onUpgrade 的 from<8 分支。
      final Database db = await openDb();
      expect(await db.query('questions'), isEmpty);
      expect(await db.query('exam_profiles'), hasLength(1));
      expect(await db.query('subjects'), hasLength(1));
      expect(await db.query('knowledge_nodes'), hasLength(1));
    });
  });
}
