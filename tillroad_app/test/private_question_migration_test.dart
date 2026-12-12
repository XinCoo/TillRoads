// 首次启动私有题迁移（任务 F）的单元测试。
//
// 为什么用 FFI 真库 + 假 HTTP：
//   迁移的价值一半在「本地 questions 表到底空不空」这个判定上
//   （`countByUser(includeOfficial: false)`），另一半在「写进去的行能不能
//   被练习/模考抽出来」。这两条都只有真跑 SQLite 才验得到；
//   而云端那一侧用 `MockClient` 造响应，比连真后端稳定且能造边界
//   （假 total、详情 404、列表为空）。
//
// 覆盖范围（对应任务书 F1/F2/F3）：
//   1. F1 正向：本地空 + 云端有私有题 → 全部落库，且带 answer（详情补拉生效）；
//   2. F1 否定：本地已有私有题 → 一次请求都不发；
//   3. F1 边界：本地只有官方题仍算「空」（`includeOfficial: false` 的意义）；
//   4. F2：跑过一次后标记落库，第二次直接跳过、零请求；
//   5. F3：云端没有私有题 → 空操作但同样打标记；
//   6. 详情失败/超上限时仍然落库（缺答案），不丢题；
//   7. 云端脏题型被归一到 9 种之一。

import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:path/path.dart' as p;
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:tillroad_app/api/api_client.dart';
import 'package:tillroad_app/config/api_config.dart' show kDemoUserId;
import 'package:tillroad_app/local/dao/question_dao.dart';
import 'package:tillroad_app/local/dao/table_daos.dart';
import 'package:tillroad_app/local/local_db.dart';
import 'package:tillroad_app/local/private_question_migration.dart';

void main() {
  setUpAll(() {
    sqfliteFfiInit();
    LocalDb.debugFactoryOverride = databaseFactoryFfi;
  });

  late Directory tempDir;
  late String dbPath;

  setUp(() async {
    tempDir = await Directory.systemTemp.createTemp('tillroad_migrate_test_');
    dbPath = p.join(tempDir.path, 'test.db');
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

  // ── 假云端 ────────────────────────────────────────────────────────────────

  /// 造一条云端题（与 `server/routes/questions.mjs` 的列表项同名字段）。
  Map<String, Object?> cloudQuestion(
    String id, {
    String stem = '',
    String type = 'choice',
    List<Map<String, String>>? options,
    String? answer,
    bool withHash = true,
  }) {
    return <String, Object?>{
      'id': id,
      'source': 'manual',
      'subject_id': null,
      'knowledge_node_id': null,
      'type': type,
      'stem': stem.isEmpty ? '题目 $id' : stem,
      'options': options,
      'difficulty': 'medium',
      'tags': <String>['迁移'],
      'is_subjective': false,
      'is_official': false,
      'content_hash': withHash ? 'hash-$id' : null,
      'owner_user_id': kDemoUserId,
      'created_at': '2026-01-01T00:00:00.000Z',
      'updated_at': '2026-01-02T00:00:00.000Z',
      'version': 3,
      // 详情才有答案：列表项的 answer 恒为 null，正是要验的点。
      'answer': answer,
      'analysis': null,
      'formula_text': null,
    };
  }

  /// 记录所有被请求的路径（用于断言「零请求」）。
  final List<String> calls = <String>[];

  ApiClient fakeApi(
    Map<String, Map<String, Object?>> details, {
    Map<String, Object?>? listOverride,
    int listPageSize = 200,
    bool withItemsKey = true,
    Set<String> failingDetailIds = const <String>{},
  }) {
    calls.clear();
    final MockClient client = MockClient((http.Request request) async {
      final String path = request.url.path;
      calls.add(path);
      if (path == '/questions') {
        // 刻意让 total 与 items.length 相等（后端就是这么返回的假 total），
        // 迁移代码若用 total 判断分页就会原地踏步。
        final List<Map<String, Object?>> items = listOverride != null
            ? (listOverride['items']! as List).cast<Map<String, Object?>>()
            : details.values.take(listPageSize).toList();
        final Map<String, Object?> body = withItemsKey
            ? <String, Object?>{'items': items, 'total': items.length}
            : <String, Object?>{'rows': items}; // 非约定形状 → 迁移应判为 0 条
        return http.Response(jsonEncode(body), 200,
            headers: <String, String>{'content-type': 'application/json'});
      }
      final String id = path.split('/').last;
      if (failingDetailIds.contains(id)) {
        return http.Response(jsonEncode(<String, Object?>{'error': 'not_found'}), 404,
            headers: <String, String>{'content-type': 'application/json'});
      }
      final Map<String, Object?>? detail = details[id];
      if (detail == null) {
        return http.Response(jsonEncode(<String, Object?>{'error': 'not_found'}), 404,
            headers: <String, String>{'content-type': 'application/json'});
      }
      return http.Response(jsonEncode(detail), 200,
          headers: <String, String>{'content-type': 'application/json'});
    });
    return ApiClient(client: client, baseUrl: 'http://localhost:1');
  }

  Future<int> localQuestionCount() async {
    final db = await LocalDb.instance.database;
    return const QuestionDao().countByUser(db, kDemoUserId, includeOfficial: false);
  }

  // ── F1 正向 ───────────────────────────────────────────────────────────────

  test('F1：本地空 + 云端有私有题 → 全部落库且带答案', () async {
    final Map<String, Map<String, Object?>> details = <String, Map<String, Object?>>{
      'q1': cloudQuestion('q1', stem: '质数是？', answer: 'C'),
      'q2': cloudQuestion('q2', stem: '1+1=？', type: 'fill', answer: '2'),
    };
    final PrivateQuestionMigrationResult r =
        await migratePrivateQuestions(client: fakeApi(details));

    expect(r.ran, isTrue);
    expect(r.error, isNull);
    expect(r.remote, 2);
    expect(r.inserted, 2);
    expect(r.detailMissing, 0);
    expect(await localQuestionCount(), 2);

    final db = await LocalDb.instance.database;
    final List<LocalQuestion> rows = await const QuestionDao().listByUser(db, kDemoUserId);
    final LocalQuestion q1 = rows.firstWhere((LocalQuestion q) => q.stem == '质数是？');
    // 关键：答案来自详情端点，不是列表端点。
    expect(q1.answer, 'C');
    expect(q1.serverId, 'q1');
    expect(q1.isOfficial, isFalse);
    expect(q1.version, 3);
    // local_id 是本地随机 UUID，不等于 server_id。
    expect(q1.localId, isNot('q1'));
  });

  // ── F1 否定条件 ───────────────────────────────────────────────────────────

  test('F1：本地已有私有题 → 不发任何请求', () async {
    // 先手动放一道私有题。
    final db = await LocalDb.instance.database;
    await const QuestionDao().insertQuestion(
      db,
      LocalQuestion(
        localId: 'local-existing',
        userId: kDemoUserId,
        type: 'choice',
        stem: '本地已有的题',
        contentHash: 'hash-existing',
        createdAt: '2026-01-01T00:00:00.000Z',
        updatedAt: '2026-01-01T00:00:00.000Z',
      ),
    );

    final ApiClient api = fakeApi(<String, Map<String, Object?>>{
      'q1': cloudQuestion('q1'),
    });
    final PrivateQuestionMigrationResult r =
        await migratePrivateQuestions(client: api);

    expect(r.ran, isFalse);
    expect(r.reason, 'skipped_local_not_empty');
    expect(calls, isEmpty);
    expect(await localQuestionCount(), 1);
  });

  test('F1：本地只有官方题仍算空（includeOfficial: false 的意义）', () async {
    final db = await LocalDb.instance.database;
    await const QuestionDao().insertQuestion(
      db,
      LocalQuestion(
        localId: 'official-1',
        userId: kDemoUserId,
        type: 'choice',
        stem: '官方题',
        contentHash: 'hash-official',
        isOfficial: true,
        createdAt: '2026-01-01T00:00:00.000Z',
        updatedAt: '2026-01-01T00:00:00.000Z',
      ),
    );

    final PrivateQuestionMigrationResult r = await migratePrivateQuestions(
      client: fakeApi(<String, Map<String, Object?>>{
        'q1': cloudQuestion('q1', answer: 'A'),
      }),
    );

    // 若判定用默认口径（含官方题），这里会是 skipped_local_not_empty，
    // 升级用户就永远拿不回自己的题。
    expect(r.ran, isTrue);
    expect(r.inserted, 1);
    expect(await localQuestionCount(), 1);
  });

  // ── F2 ────────────────────────────────────────────────────────────────────

  test('F2：跑过一次后第二次直接跳过、零请求', () async {
    final Map<String, Map<String, Object?>> details = <String, Map<String, Object?>>{
      'q1': cloudQuestion('q1', answer: 'A'),
    };

    final PrivateQuestionMigrationResult first =
        await migratePrivateQuestions(client: fakeApi(details));
    expect(first.ran, isTrue);
    final int callsAfterFirst = calls.length;
    expect(callsAfterFirst, greaterThan(0));

    final PrivateQuestionMigrationResult second =
        await migratePrivateQuestions(client: fakeApi(details));
    expect(second.ran, isFalse);
    expect(second.reason, 'already_migrated');
    // fakeApi 每次都会清空 calls，所以这里为空 = 第二次没发请求。
    expect(calls, isEmpty);
    expect(await localQuestionCount(), 1);
  });

  // ── F3 ────────────────────────────────────────────────────────────────────

  test('F3：云端没有私有题 → 空操作，但打标记', () async {
    final PrivateQuestionMigrationResult r = await migratePrivateQuestions(
      client: fakeApi(<String, Map<String, Object?>>{}),
    );

    expect(r.ran, isTrue);
    expect(r.remote, 0);
    expect(r.inserted, 0);
    expect(await localQuestionCount(), 0);

    final db = await LocalDb.instance.database;
    expect(await LocalDaos.meta.getMeta(db, kPrivateQuestionMigratedKey), '1');

    // 第二次直接跳过。
    final PrivateQuestionMigrationResult again = await migratePrivateQuestions(
      client: fakeApi(<String, Map<String, Object?>>{}),
    );
    expect(again.reason, 'already_migrated');
  });

  test('分页终止靠「本页不足一页」，不识别的响应形状当作 0 条', () async {
    // `{rows: [...]}` 不是约定形状 → 应判 0 条并结束，而不是死循环。
    final PrivateQuestionMigrationResult r = await migratePrivateQuestions(
      client: fakeApi(
        <String, Map<String, Object?>>{'q1': cloudQuestion('q1')},
        withItemsKey: false,
      ),
    );
    expect(r.remote, 0);
    expect(calls.length, 1);
  });

  // ── 降级路径 ──────────────────────────────────────────────────────────────

  test('详情 404 时仍落库（缺答案但题不丢）', () async {
    final PrivateQuestionMigrationResult r = await migratePrivateQuestions(
      client: fakeApi(
        <String, Map<String, Object?>>{
          'q1': cloudQuestion('q1', stem: '拉不到详情的题'),
        },
        failingDetailIds: <String>{'q1'},
      ),
    );

    expect(r.inserted, 1);
    expect(r.detailMissing, 1);
    final db = await LocalDb.instance.database;
    final List<LocalQuestion> rows = await const QuestionDao().listByUser(db, kDemoUserId);
    expect(rows.single.answer, isNull);
    expect(rows.single.stem, '拉不到详情的题');
  });

  test('Dart 侧归一化：云端脏题型落到 9 种之一，缺 hash 时本地补算', () async {
    final Map<String, Map<String, Object?>> details = <String, Map<String, Object?>>{
      // 'single' 不在 KNOWN_TYPES 里（历史脏值）。
      'q1': cloudQuestion('q1', type: 'single', withHash: false, answer: 'A'),
    };
    final PrivateQuestionMigrationResult r =
        await migratePrivateQuestions(client: fakeApi(details));
    expect(r.inserted, 1);

    final db = await LocalDb.instance.database;
    final LocalQuestion row =
        (await const QuestionDao().listByUser(db, kDemoUserId)).single;
    expect(row.type, 'choice');
    // 没有云端 hash 时本地必须补一个非空 hash，否则后续查重永远不命中。
    expect(row.contentHash, isNotEmpty);
    expect(row.contentHash.length, 64);
  });

  test('迁移失败不抛出、只返回 error（不阻断启动链）', () async {
    final MockClient broken = MockClient((http.Request request) async {
      throw const SocketException('网络不通');
    });
    final PrivateQuestionMigrationResult r = await migratePrivateQuestions(
      client: ApiClient(client: broken, baseUrl: 'http://localhost:1'),
    );
    expect(r.ran, isTrue);
    expect(r.error, isNotNull);
    // 没有写标记：下次启动还会重试。
    final db = await LocalDb.instance.database;
    expect(await LocalDaos.meta.getMeta(db, kPrivateQuestionMigratedKey), isNull);
  });

  test('迁移进来的题能被本地抽题取到（与练习/模考同一口径）', () async {
    await migratePrivateQuestions(
      client: fakeApi(<String, Map<String, Object?>>{
        'q1': cloudQuestion('q1', stem: '能被抽到的题', answer: 'A'),
      }),
    );

    final db = await LocalDb.instance.database;
    final List<LocalQuestion> picked = await const QuestionDao().listForPractice(
      db,
      userId: kDemoUserId,
      count: 10,
      source: LocalQuestionSource.mine,
    );
    expect(picked.map((LocalQuestion q) => q.stem), contains('能被抽到的题'));
    // 抽出来必须带答案，否则作答页只能走自评。
    expect(picked.single.hasAnswer, isTrue);
  });
}
