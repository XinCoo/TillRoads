// 任务 F：首次填充把云端题库拉进本地 SQLite 的聚焦测试。
//
// 用 sqflite ffi 真库 + MockClient 假 HTTP，覆盖：
//   1. 全新填充：/questions?scope=all 的行（含官方题）落库，字段完整；
//   2. 重复填充：按 server_id / content_hash 幂等，不产生重复行；
//   3. API 失败：不抛异常，但 sync.first_fill.completed=0（下次启动重试）；
//   4. 本地未同步的私有题不被云端同 hash 行覆盖。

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

  Map<String, Object?> cloudQuestion(
    String id, {
    required String hash,
    bool official = false,
    String stem = '',
  }) {
    return <String, Object?>{
      'id': id,
      'source': official ? 'public' : 'manual',
      'subject_id': 'sub-1',
      'knowledge_node_id': 'node-1',
      'type': 'choice',
      'stem': stem.isEmpty ? '题干 $id' : stem,
      'options': <Map<String, String>>[
        <String, String>{'key': 'A', 'text': '选项 A'},
        <String, String>{'key': 'B', 'text': '选项 B'},
      ],
      'difficulty': 'medium',
      'tags': <String>['首填'],
      'is_subjective': false,
      'is_official': official,
      'content_hash': hash,
      'owner_user_id': kDemoUserId,
      'created_at': '2026-01-01T00:00:00.000Z',
      'updated_at': '2026-01-02T00:00:00.000Z',
      'version': 7,
      'answer': 'A',
      'analysis': '解析 $id',
      'formula_text': null,
    };
  }

  /// 题库以外的端点一律返回空列表，让测试只聚焦题目步骤。
  ApiClient fakeApi({
    required List<Map<String, Object?>> questions,
    bool questionFails = false,
  }) {
    final MockClient mock = MockClient((http.Request request) async {
      final String path = request.url.path;
      if (path == '/questions') {
        expect(request.url.queryParameters['scope'], 'all');
        if (questionFails) {
          return http.Response('server exploded', 500);
        }
        return http.Response(
          jsonEncode(<String, Object?>{
            'items': questions,
            'total': questions.length,
          }),
          200,
          headers: <String, String>{'content-type': 'application/json'},
        );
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

  test('fresh fill pulls cloud questions including official ones', () async {
    final ApiClient client = fakeApi(
      questions: <Map<String, Object?>>[
        cloudQuestion('q-official', hash: 'hash-official', official: true),
        cloudQuestion('q-private', hash: 'hash-private'),
      ],
    );
    try {
      expect(await ensureInitialData(client: client), isTrue);
      final List<Map<String, Object?>> rows = await localRows();
      expect(rows.length, 2);
      final Map<String, Object?> official = rows.firstWhere(
        (r) => r['server_id'] == 'q-official',
      );
      expect(official['is_official'], 1);
      expect(official['content_hash'], 'hash-official');
      expect(official['version'], 7);
      expect(official['answer'], 'A');
      expect(official['subject_id'], 'sub-1');
      expect(official['knowledge_node_id'], 'node-1');
      expect(jsonDecode(official['options'] as String), isA<List<dynamic>>());
      expect(await metaValue('sync.questions.row_count'), '2');
    } finally {
      client.close();
    }
  });

  test('repeat fill is idempotent (no duplicate rows)', () async {
    final List<Map<String, Object?>> questions = <Map<String, Object?>>[
      cloudQuestion('q-official', hash: 'hash-official', official: true),
      cloudQuestion('q-private', hash: 'hash-private'),
    ];
    final ApiClient first = fakeApi(questions: questions);
    final Database db = await LocalDb.instance.database;
    try {
      expect(await ensureInitialData(client: first), isTrue);
      // 复跑首填要先清完成标记，否则指纹守卫会直接跳过（与生产重启行为一致）。
      await LocalDaos.meta.setMeta(db, 'sync.first_fill.completed', '0');
      final ApiClient second = fakeApi(questions: questions);
      expect(await ensureInitialData(client: second), isTrue);
      expect((await localRows()).length, 2);
      expect(await metaValue('sync.questions.row_count'), '2');
    } finally {
      first.close();
    }
  });

  test('API failure marks fill incomplete and does not crash', () async {
    final ApiClient client = fakeApi(
      questions: const <Map<String, Object?>>[],
      questionFails: true,
    );
    try {
      expect(await ensureInitialData(client: client), isFalse);
      expect((await localRows()).isEmpty, isTrue);
      expect(await metaValue('sync.first_fill.completed'), '0');
    } finally {
      client.close();
    }
  });

  test('local unsynced question is not clobbered by cloud row', () async {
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

    final ApiClient client = fakeApi(
      questions: <Map<String, Object?>>[
        cloudQuestion('cloud-copy', hash: hash, official: true),
      ],
    );
    try {
      expect(await ensureInitialData(client: client), isTrue);
      final Map<String, Object?>? local = await dao.getByLocalId(
        db,
        'local-unsynced',
      );
      expect(local, isNotNull);
      expect(local!['stem'], '本地未推送的题');
      expect(local['sync_state'], SyncState.pendingCreate);
      final List<Map<String, Object?>> rows = await localRows();
      expect(rows.length, 1);
    } finally {
      client.close();
    }
  });
}
