// 阶段2b-1（F3）：题库纯本地化后首填不再拉 /questions。
//
// 用 sqflite ffi 真库 + MockClient 假 HTTP，覆盖：
//   1. 全新填充：不请求 /questions，questions 表为空、row_count 记 0；
//   2. 重复填充：不产生题目行；
//   3. 其它端点失败：仍标记 incomplete（不影响题目步骤）；
//   4. 本地题（含未同步）不被首填改写。

import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:tillroad_app/api/api_client.dart';
import 'package:tillroad_app/config/api_config.dart';
import 'package:tillroad_app/config/local_config.dart' show kLocalDbReady;
import 'package:tillroad_app/local/dao/dao_base.dart';
import 'package:tillroad_app/local/dao/question_dao.dart';
import 'package:tillroad_app/local/dao/table_daos.dart';
import 'package:tillroad_app/local/first_fill.dart';
import 'package:tillroad_app/local/local_db.dart';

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
    await initializeApiToken();
    tempDir = await Directory.systemTemp.createTemp('tillroad_fill_q_test_');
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

  /// 题库以外的端点一律返回空列表；/questions 若被调用则断言失败。
  ApiClient fakeApi({bool subjectsFails = false}) {
    final MockClient mock = MockClient((http.Request request) async {
      final String path = request.url.path;
      if (path == '/questions') {
        fail('F3：题库已本地化，首填不应请求 /questions');
      }
      if (subjectsFails &&
          (path.contains('subject') || path.contains('profile'))) {
        return http.Response('server exploded', 500);
      }
      return http.Response(
        jsonEncode(<String, Object?>{'items': <Object>[], 'total': 0}),
        200,
        headers: <String, String>{'content-type': 'application/json'},
      );
    });
    return ApiClient(baseUrl: 'http://fake', client: mock);
  }

  Future<List<Map<String, Object?>>> localRows() =>
      LocalDb.instance.database.then((db) => db.query('questions'));

  Future<String?> metaValue(String key) =>
      LocalDb.instance.database.then((db) => LocalDaos.meta.getMeta(db, key));

  test('fresh fill does not pull cloud questions (local-only)', () async {
    final ApiClient client = fakeApi();
    try {
      expect(await ensureInitialData(client: client), isTrue);
      expect(await localRows(), isEmpty);
      expect(await metaValue('sync.questions.row_count'), '0');
      expect(await metaValue('sync.first_fill.completed'), '1');
    } finally {
      client.close();
    }
  });

  test('repeat fill still creates no question rows', () async {
    final Database db = await LocalDb.instance.database;
    final ApiClient first = fakeApi();
    try {
      expect(await ensureInitialData(client: first), isTrue);
      await LocalDaos.meta.setMeta(db, 'sync.first_fill.completed', '0');
      final ApiClient second = fakeApi();
      expect(await ensureInitialData(client: second), isTrue);
      expect(await localRows(), isEmpty);
      expect(await metaValue('sync.questions.row_count'), '0');
      second.close();
    } finally {
      first.close();
    }
  });

  test(
    'other endpoint failure marks fill incomplete, no question writes',
    () async {
      final ApiClient client = fakeApi(subjectsFails: true);
      try {
        expect(await ensureInitialData(client: client), isFalse);
        expect(await localRows(), isEmpty);
        expect(await metaValue('sync.first_fill.completed'), '0');
      } finally {
        client.close();
      }
    },
  );

  test('local questions (including unsynced) are left untouched', () async {
    const String hash = 'hash-local-unsynced';
    final Database db = await LocalDb.instance.database;
    const QuestionDao dao = QuestionDao();
    final String now = nowIso();
    await dao.insertQuestion(
      db,
      LocalQuestion(
        localId: 'local-unsynced',
        userId: kDemoUserId,
        type: 'choice',
        stem: '本地未推送的题',
        contentHash: hash,
        createdAt: now,
        updatedAt: now,
        version: 1,
      ),
    );
    await db.update(
      'questions',
      <String, Object?>{'sync_state': SyncState.pendingCreate},
      where: 'local_id = ?',
      whereArgs: <Object?>['local-unsynced'],
    );

    final ApiClient client = fakeApi();
    try {
      expect(await ensureInitialData(client: client), isTrue);
      final Map<String, Object?>? local = await dao.getByLocalId(
        db,
        'local-unsynced',
      );
      expect(local, isNotNull);
      expect(local!['stem'], '本地未推送的题');
      expect(local['sync_state'], SyncState.pendingCreate);
      expect((await localRows()).length, 1);
    } finally {
      client.close();
    }
  });
}
