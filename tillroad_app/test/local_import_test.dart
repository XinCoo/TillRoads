// 本地导入（`lib/local/local_import.dart`）的单元测试（任务 C）。
//
// 为什么用 FFI 真库而不是 mock：导入的价值几乎全在「SQL 写对了没」——
// `content_hash` 是否真的算出来并落库、同 hash 是否真的被判重、
// 科目是否真的按 name 匹配到了已有的那行、考点是否真的按
// (subject_id, parent_id, title) 逐层建出来。把 DAO mock 掉就只剩
// 「函数被调用了」，验不到这几条。
//
// 为什么每个用例一个临时库文件（与 `local_db_test.dart` / `local_practice_test.dart`
// 同一套搭法）：`LocalDb` 是单例全局状态，上一个用例留下的连接会让下一个用例
// 读到脏数据；而 `LocalDb.debugPathOverride` 的关闭/清理必须成对。
//
// 覆盖范围（对应任务书验收项）：
//   1. JSON 数组导入 3 题 → added == 3、表里 3 行、content_hash 非空；
//   2. 同一文件再导一次 → added == 0 / duplicated == 3（全判重）；
//   3. `.tillroad`（gzip 后的同一 JSON）与 `.json` 等价；
//   4. 科目自动匹配：名字命中已有科目 → 落到该 subject_id；命中不到 → 落到「未分类」；
//   5. 考点自动创建：node = "函数" → knowledge_nodes 新增一行且 subject_id 正确。

import 'dart:convert';
import 'dart:io';

// 只为拿到 debugPrint —— 性能用例要把真实耗时打出来，否则断言失败时只能看到
// 「超过 1s」而不知道具体是多少，回归定位会变成猜。
import 'package:flutter/foundation.dart' show debugPrint;
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:tillroad_app/config/api_config.dart';
import 'package:tillroad_app/config/local_config.dart';
import 'package:tillroad_app/local/dao/dao_base.dart';
import 'package:tillroad_app/local/dao/question_dao.dart'
    show LocalQuestion, QuestionDao;
import 'package:tillroad_app/local/dao/table_daos.dart';
import 'package:tillroad_app/local/local_db.dart';
import 'package:tillroad_app/local/local_import.dart';
import 'package:tillroad_app/local/write_queue.dart' show newLocalId;
import 'package:tillroad_app/pages/question_import_page.dart'
    show importSubjectRowLabel;

void main() {
  setUpAll(() {
    // sqflite 在 `flutter test` 的宿主环境（Windows）没有平台实现，
    // 必须桥到宿主自带的 sqlite3。
    sqfliteFfiInit();
    LocalDb.debugFactoryOverride = databaseFactoryFfi;
  });

  late Directory tempDir;
  late String dbPath;

  setUp(() async {
    tempDir = await Directory.systemTemp.createTemp('tillroad_import_test_');
    dbPath = p.join(tempDir.path, 'test.db');
    LocalDb.debugPathOverride = dbPath;
    await LocalDb.instance.close();

    // `importQuestionsLocally` 的守卫是 `kLocalDbReady`：它是启动流程设置的
    // 全局标志，在纯单测里没人会去置它，所以用例必须自己打开。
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

  // ── 测试数据 ──────────────────────────────────────────────────────────────

  /// 三题的最小合法 JSON 数组：单选 / 填空 / 多选。
  ///
  /// 刻意每题带 `subject`，这样同一个 fixture 既能测「按名匹配」，
  /// 也能测「匹配不到 → 未分类」。
  String questionsJson({String subject = '数学', String? node}) {
    final List<Map<String, Object?>> items = <Map<String, Object?>>[
      <String, Object?>{
        'type': 'choice',
        'stem': '下列哪个是质数？',
        'options': <String>['A. 4', 'B. 6', 'C. 7', 'D. 9'],
        'answer': 'C',
        'subject': subject,
        'node': ?node,
      },
      <String, Object?>{
        'type': '填空',
        'stem': '1 + 1 = ____',
        'answer': '2',
        'subject': subject,
        'node': ?node,
      },
      <String, Object?>{
        'type': 'multi',
        'stem': '下列哪些是偶数？',
        'options': <Map<String, String>>[
          <String, String>{'key': 'A', 'text': '2'},
          <String, String>{'key': 'B', 'text': '3'},
          <String, String>{'key': 'C', 'text': '4'},
        ],
        'answer': <String>['A', 'C'],
        'subject': subject,
        'node': ?node,
      },
    ];
    return jsonEncode(items);
  }

  List<int> utf8Bytes(String text) => utf8.encode(text);

  List<int> gzipBytes(String text) => gzip.encode(utf8Bytes(text));

  /// 建一份该用户的 exam_profile（subjects.exam_profile_id 是 NOT NULL，
  /// 没有档案就建不出科目）。
  Future<String> seedProfile() async {
    final dynamic db = await LocalDb.instance.database;
    final String id = 'profile-test-1';
    final String now = nowIso();
    await LocalDaos.examProfiles.insert(db, <String, Object?>{
      Col.localId: id,
      Col.serverId: null,
      Col.syncState: SyncState.synced,
      Col.userId: kDemoUserId,
      'target_label': '测试目标',
      'status': 'active',
      Col.createdAt: now,
      Col.updatedAt: now,
      Col.version: 1,
    });
    return id;
  }

  Future<void> seedSubject(String examProfileId, String name, {String? localId}) async {
    final dynamic db = await LocalDb.instance.database;
    final String now = nowIso();
    await LocalDaos.subjects.insert(db, <String, Object?>{
      Col.localId: localId ?? 'subject-$name',
      Col.serverId: null,
      Col.syncState: SyncState.synced,
      'exam_profile_id': examProfileId,
      'name': name,
      Col.createdAt: now,
      Col.updatedAt: now,
      Col.version: 1,
    });
  }

  Future<List<Map<String, Object?>>> allQuestions() async {
    final dynamic db = await LocalDb.instance.database;
    return db.query('questions', where: 'user_id = ?', whereArgs: <Object?>[kDemoUserId]);
  }

  Future<List<Map<String, Object?>>> allNodes() async {
    final dynamic db = await LocalDb.instance.database;
    return db.query('knowledge_nodes');
  }

  // ── 1. JSON 数组导入 ──────────────────────────────────────────────────────
  group('JSON 数组导入', () {
    test('3 题全部新增，content_hash 非空且互不相同', () async {
      await seedProfile();
      final ImportLocalResult result = await importQuestionsLocally(
        filename: 'questions.json',
        bytes: utf8Bytes(questionsJson()),
      );

      expect(result.error, isNull, reason: '导入不该失败：${result.error}');
      expect(result.added, 3);
      expect(result.duplicated, 0);
      expect(result.failed, 0);

      final List<Map<String, Object?>> rows = await allQuestions();
      expect(rows.length, 3);

      for (final Map<String, Object?> row in rows) {
        final String hash = row['content_hash']! as String;
        expect(hash.length, 64, reason: 'content_hash 必须是 64 位 sha256 hex');
        expect(row['sync_state'], SyncState.synced);
        expect(row['server_id'], isNull, reason: '本地新建的题云端没有 id');
        expect(row['import_filename'], 'questions.json');
      }
      final Set<Object?> hashes = rows.map((Map<String, Object?> r) => r['content_hash']).toSet();
      expect(hashes.length, 3, reason: '三题内容不同，hash 不该撞车');
    });

    test('题型推断：声明优先，未声明的按选项/答案推断', () async {
      await seedProfile();
      await importQuestionsLocally(
        filename: 'q.json',
        bytes: utf8Bytes(questionsJson()),
      );
      final List<Map<String, Object?>> rows = await allQuestions();
      final Set<Object?> types = rows.map((Map<String, Object?> r) => r['type']).toSet();
      expect(types, containsAll(<String>['choice', 'fill', 'multi']));
    });

    test('options 落库是 JSON 字符串而不是 list', () async {
      await seedProfile();
      await importQuestionsLocally(
        filename: 'q.json',
        bytes: utf8Bytes(questionsJson()),
      );
      final List<Map<String, Object?>> rows = await allQuestions();
      final Map<String, Object?> choice = rows.firstWhere(
        (Map<String, Object?> r) => r['type'] == 'choice',
      );
      final Object? options = choice['options'];
      expect(options, isA<String>(), reason: 'questions.options 列是 TEXT');
      final List<Object?> decoded = jsonDecode(options! as String) as List<Object?>;
      expect(decoded.length, 4);
      expect((decoded.first! as Map<String, Object?>)['key'], 'A');
      expect((decoded.first! as Map<String, Object?>)['text'], '4');
    });

    test('空题干的题被跳过并计入 failed，不影响其它题落库', () async {
      await seedProfile();
      final String body = jsonEncode(<Map<String, Object?>>[
        <String, Object?>{'type': 'fill', 'stem': '有效题', 'answer': '1'},
        <String, Object?>{'type': 'fill', 'stem': '   ', 'answer': '2'},
        <String, Object?>{'stem': ''},
      ]);
      final ImportLocalResult result = await importQuestionsLocally(
        filename: 'mixed.json',
        bytes: utf8Bytes(body),
      );
      expect(result.added, 1);
      expect(result.failed, 2);
      expect(result.errors.length, 2);
      expect((await allQuestions()).length, 1);
    });
  });

  // ── 2. 重复导入全判重 ────────────────────────────────────────────────────
  group('查重', () {
    test('同一文件再导一次 → added == 0, duplicated == 3', () async {
      await seedProfile();
      final List<int> bytes = utf8Bytes(questionsJson());

      final ImportLocalResult first = await importQuestionsLocally(
        filename: 'q.json',
        bytes: bytes,
      );
      expect(first.added, 3);

      final ImportLocalResult second = await importQuestionsLocally(
        filename: 'q.json',
        bytes: bytes,
      );
      expect(second.error, isNull);
      expect(second.added, 0);
      expect(second.duplicated, 3);
      expect(second.allSkipped, isTrue, reason: '全判重是正常收尾，不是错误');
      expect(second.duplicates.length, 3);
      expect(second.duplicates.every((ImportLocalDuplicate d) => !d.inFile), isTrue);

      expect((await allQuestions()).length, 3, reason: '重复导入不该多出任何行');
    });

    test('同一文件内部重复也要判重', () async {
      await seedProfile();
      final String body = jsonEncode(<Map<String, Object?>>[
        <String, Object?>{'stem': '同一道题', 'answer': '1', 'type': 'fill'},
        <String, Object?>{'stem': '同一道题', 'answer': '1', 'type': 'fill'},
        <String, Object?>{'stem': '另一道题', 'answer': '2', 'type': 'fill'},
      ]);
      final ImportLocalResult result = await importQuestionsLocally(
        filename: 'dup.json',
        bytes: utf8Bytes(body),
      );
      expect(result.added, 2);
      expect(result.duplicated, 1);
      expect(result.duplicates.single.inFile, isTrue, reason: '文件内重复要和「题库已有」区分开');
    });
  });

  // ── 3. .tillroad（gzip 后的同一 JSON）等价 ───────────────────────────────
  group('.tillroad', () {
    test('gzip 压缩的同一份 JSON 与 .json 导入结果等价', () async {
      await seedProfile();
      final ImportLocalResult plain = await importQuestionsLocally(
        filename: 'questions.json',
        bytes: utf8Bytes(questionsJson()),
      );
      expect(plain.added, 3);

      // 换一个空库再导 .tillroad，避免与上一轮的 3 道题判重。
      await LocalDb.instance.close();
      final Directory second = await Directory.systemTemp.createTemp('tillroad_import_t2_');
      try {
        LocalDb.debugPathOverride = p.join(second.path, 'test2.db');
        await seedProfile();
        final ImportLocalResult packed = await importQuestionsLocally(
          filename: 'questions.tillroad',
          bytes: gzipBytes(questionsJson()),
        );
        expect(packed.error, isNull);
        expect(packed.added, 3, reason: '.tillroad 解压后应与 .json 完全等价');
        expect(packed.duplicated, 0);

        final List<Map<String, Object?>> rows = await allQuestions();
        expect(rows.length, 3);
        final Set<Object?> hashes =
            rows.map((Map<String, Object?> r) => r['content_hash']).toSet();
        expect(hashes.length, 3);
      } finally {
        await LocalDb.instance.close();
        LocalDb.debugPathOverride = dbPath;
        if (second.existsSync()) second.deleteSync(recursive: true);
      }
    });

    test('损坏的 .tillroad 返回 error 而不是抛异常', () async {
      await seedProfile();
      final ImportLocalResult result = await importQuestionsLocally(
        filename: 'broken.tillroad',
        bytes: <int>[1, 2, 3, 4, 5],
      );
      expect(result.error, isNotNull);
      expect(result.error, contains('解压失败'));
      expect(result.added, 0);
    });
  });

  // ── 4. 科目自动匹配 ──────────────────────────────────────────────────────
  group('科目自动匹配', () {
    test('名字命中已有科目 → 落到该 subject_id', () async {
      final String profileId = await seedProfile();
      await seedSubject(profileId, '数学', localId: 'subject-math');

      final ImportLocalResult result = await importQuestionsLocally(
        filename: 'q.json',
        bytes: utf8Bytes(questionsJson(subject: '数学')),
      );
      expect(result.added, 3);

      final List<Map<String, Object?>> rows = await allQuestions();
      for (final Map<String, Object?> row in rows) {
        expect(row['subject_id'], 'subject-math', reason: '应该命中已有的「数学」而不是新建');
      }
      expect(result.subjectMatches.single.name, '数学');
      expect(result.subjectMatches.single.created, isFalse);
    });

    test('名字忽略大小写与首尾空白', () async {
      final String profileId = await seedProfile();
      await seedSubject(profileId, 'Math', localId: 'subject-math-en');

      final ImportLocalResult result = await importQuestionsLocally(
        filename: 'q.json',
        bytes: utf8Bytes(questionsJson(subject: '  math  ')),
      );
      expect(result.added, 3);
      for (final Map<String, Object?> row in await allQuestions()) {
        expect(row['subject_id'], 'subject-math-en');
      }
    });

    test('匹配不到 → 落到「未分类」并把它建出来', () async {
      await seedProfile();
      final ImportLocalResult result = await importQuestionsLocally(
        filename: 'q.json',
        bytes: utf8Bytes(questionsJson(subject: '不存在')),
      );
      expect(result.added, 3);

      final dynamic db = await LocalDb.instance.database;
      final List<Map<String, Object?>> subjects = await db.query(
        'subjects',
        where: 'name = ?',
        whereArgs: <Object?>[kImportFallbackSubjectName],
      );
      expect(subjects.length, 1, reason: '「未分类」应该只建一次，三题共用');
      final String fallbackId = subjects.single['local_id']! as String;

      for (final Map<String, Object?> row in await allQuestions()) {
        expect(row['subject_id'], fallbackId);
      }
      expect(result.subjectMatches.single.created, isTrue);
    });

    test('没有 exam_profile 时兜底建一份「未命名目标」', () async {
      // 刻意不 seedProfile：subjects.exam_profile_id NOT NULL，
      // 兜底逻辑必须自己把档案建出来。
      final ImportLocalResult result = await importQuestionsLocally(
        filename: 'q.json',
        bytes: utf8Bytes(questionsJson(subject: '不存在')),
      );
      expect(result.added, 3);

      final dynamic db = await LocalDb.instance.database;
      final List<Map<String, Object?>> profiles = await db.query('exam_profiles');
      expect(profiles.length, 1);
      expect(profiles.single['target_label'], kImportFallbackProfileLabel);
    });

    test('uniform 模式：所选 subjectId 直接透传，不看文件里的 subject', () async {
      final String profileId = await seedProfile();
      await seedSubject(profileId, '英语', localId: 'subject-en');

      final ImportLocalResult result = await importQuestionsLocally(
        filename: 'q.json',
        bytes: utf8Bytes(questionsJson(subject: '数学')),
        subjectMode: kImportSubjectModeUniform,
        subjectId: 'subject-en',
      );
      expect(result.added, 3);
      for (final Map<String, Object?> row in await allQuestions()) {
        expect(row['subject_id'], 'subject-en');
      }
      expect(result.subjectMatch?.uniform, isTrue);
    });
  });

  // ── 5. 考点自动创建 ──────────────────────────────────────────────────────
  group('考点自动创建', () {
    test('node = "函数" → knowledge_nodes 新增一行且 subject_id 正确', () async {
      final String profileId = await seedProfile();
      await seedSubject(profileId, '数学', localId: 'subject-math');

      final ImportLocalResult result = await importQuestionsLocally(
        filename: 'q.json',
        bytes: utf8Bytes(questionsJson(subject: '数学', node: '函数')),
      );
      expect(result.added, 3);
      expect(result.nodesCreated, 1, reason: '三题用同一个考点，只该建一次');

      final List<Map<String, Object?>> nodes = await allNodes();
      expect(nodes.length, 1);
      expect(nodes.single['title'], '函数');
      expect(nodes.single['subject_id'], 'subject-math');
      expect(nodes.single['parent_id'], isNull, reason: '单层路径是根节点');

      for (final Map<String, Object?> row in await allQuestions()) {
        expect(row['knowledge_node_id'], nodes.single['local_id']);
      }
    });

    test('多层级路径逐层创建，parent_id 串起来', () async {
      final String profileId = await seedProfile();
      await seedSubject(profileId, '数学', localId: 'subject-math');

      final ImportLocalResult result = await importQuestionsLocally(
        filename: 'q.json',
        bytes: utf8Bytes(questionsJson(subject: '数学', node: '代数/函数/单调性')),
      );
      expect(result.added, 3);
      expect(result.nodesCreated, 3);
      expect(result.createdNodePaths, containsAll(<String>['代数', '代数/函数', '代数/函数/单调性']));

      final List<Map<String, Object?>> nodes = await allNodes();
      expect(nodes.length, 3);

      Map<String, Object?> byTitle(String title) =>
          nodes.firstWhere((Map<String, Object?> n) => n['title'] == title);
      final Map<String, Object?> root = byTitle('代数');
      final Map<String, Object?> mid = byTitle('函数');
      final Map<String, Object?> leaf = byTitle('单调性');

      expect(root['parent_id'], isNull);
      expect(mid['parent_id'], root['local_id']);
      expect(leaf['parent_id'], mid['local_id']);
      // 三题共用同一条路径，最末端是「单调性」。
      for (final Map<String, Object?> row in await allQuestions()) {
        expect(row['knowledge_node_id'], leaf['local_id']);
      }
    });

    test('已存在的考点复用而不是重建', () async {
      final String profileId = await seedProfile();
      await seedSubject(profileId, '数学', localId: 'subject-math');
      final dynamic db = await LocalDb.instance.database;
      final String now = nowIso();
      await LocalDaos.knowledgeNodes.insert(db, <String, Object?>{
        Col.localId: 'node-func',
        Col.serverId: null,
        Col.syncState: SyncState.synced,
        'subject_id': 'subject-math',
        'title': '函数',
        'parent_id': null,
        'weight_to_target': 0,
        Col.createdAt: now,
        Col.updatedAt: now,
        Col.version: 1,
      });

      final ImportLocalResult result = await importQuestionsLocally(
        filename: 'q.json',
        bytes: utf8Bytes(questionsJson(subject: '数学', node: '函数')),
      );
      expect(result.added, 3);
      expect(result.nodesCreated, 0, reason: '已有考点应该复用');
      expect((await allNodes()).length, 1);
      for (final Map<String, Object?> row in await allQuestions()) {
        expect(row['knowledge_node_id'], 'node-func');
      }
    });
  });

  // ── 6. 进度与失败收敛 ────────────────────────────────────────────────────
  group('进度与错误收敛', () {
    test('四个阶段都回调，且 done 是最后一个', () async {
      await seedProfile();
      final List<ImportLocalProgress> seen = <ImportLocalProgress>[];
      await importQuestionsLocally(
        filename: 'q.json',
        bytes: utf8Bytes(questionsJson()),
        onProgress: seen.add,
      );
      final List<ImportLocalPhase> phases =
          seen.map((ImportLocalProgress p) => p.phase).toList();
      expect(phases, contains(ImportLocalPhase.parsing));
      expect(phases, contains(ImportLocalPhase.deduping));
      expect(phases, contains(ImportLocalPhase.writing));
      expect(phases.last, ImportLocalPhase.done);
      expect(seen.every((ImportLocalProgress p) => p.label.isNotEmpty), isTrue);
    });

    test('kLocalDbReady == false 时直接返回错误，不悄悄走云端', () async {
      kLocalDbReady = false;
      final ImportLocalResult result = await importQuestionsLocally(
        filename: 'q.json',
        bytes: utf8Bytes(questionsJson()),
      );
      expect(result.error, '本地数据库不可用');
      expect(result.added, 0);
    });

    test('JSON 语法错 → error，不抛异常', () async {
      await seedProfile();
      final ImportLocalResult result = await importQuestionsLocally(
        filename: 'bad.json',
        bytes: utf8Bytes('{ this is not json'),
      );
      expect(result.error, isNotNull);
      expect(result.error, contains('JSON 解析失败'));
    });

    test('顶层既不是数组也没有 questions → error', () async {
      await seedProfile();
      final ImportLocalResult result = await importQuestionsLocally(
        filename: 'obj.json',
        bytes: utf8Bytes(jsonEncode(<String, Object?>{'foo': 'bar'})),
      );
      expect(result.error, contains('顶层既不是数组'));
    });

    test('对象形状 {questions:[...]} 也能导', () async {
      await seedProfile();
      final String body = jsonEncode(<String, Object?>{
        'questions': <Map<String, Object?>>[
          <String, Object?>{'stem': '对象形状的题', 'type': 'fill', 'answer': '1', 'subject': '数学'},
        ],
      });
      final ImportLocalResult result = await importQuestionsLocally(
        filename: 'obj.json',
        bytes: utf8Bytes(body),
      );
      expect(result.error, isNull);
      expect(result.added, 1);
    });
  });

  // ── 7. 111 题真实规模（性能预算）────────────────────────────────────────
  //
  // 为什么是 111：这是用户真实的一份题库文件条数，任务书给的硬指标是
  // 「111 题 < 5 秒」。这里按更严的 1 秒卡 —— 本地解析 + 一次 SELECT 建 hash 集
  // + 单事务 Batch 写入在宿主机器上是毫秒级，留 1 秒余量足够吸收 CI 抖动，
  // 又能在实现退化成「逐题查库」时立刻红。
  //
  // 注意断言用的是 `result.elapsedMs`（函数内部 Stopwatch），不包含
  // `LocalDb.instance.database` 的首次开库/建表开销 —— 那部分属于冷启动，
  // 真实 App 里早就在启动时付过了。
  group('111 题规模', () {
    String bulkJson(int count) {
      final List<Map<String, Object?>> items = <Map<String, Object?>>[
        for (int i = 0; i < count; i++)
          <String, Object?>{
            'type': i % 3 == 0 ? 'choice' : (i % 3 == 1 ? 'fill' : 'multi'),
            'stem': '第 $i 道题：下列关于数列极限的说法哪个正确？',
            'options': <String>['A. 说法一', 'B. 说法二', 'C. 说法三', 'D. 说法四'],
            'answer': i % 3 == 2 ? <String>['A', 'C'] : 'A',
            'subject': '数学',
            'node': '函数/极限',
          },
      ];
      return jsonEncode(items);
    }

    test('111 题首次导入 < 1s，且全部落库', () async {
      await seedProfile();
      final List<int> bytes = utf8Bytes(bulkJson(111));
      final ImportLocalResult result = await importQuestionsLocally(
        filename: 'bulk.json',
        bytes: bytes,
      );

      expect(result.error, isNull, reason: '导入不该失败：${result.error}');
      expect(result.added, 111);
      expect(result.failed, 0);
      expect((await allQuestions()).length, 111);

      // 性能：放宽到 1s（任务书是 < 5s）。print 出来便于人工核对真实耗时。
      debugPrint('111 题首导耗时：${result.elapsedMs}ms');
      expect(result.elapsedMs, lessThan(1000),
          reason: '111 题导入花了 ${result.elapsedMs}ms，超过 1s 预算');

      // 考点：函数/极限应该是 2 层，各建一次后复用（111 题共用同一路径）。
      final List<Map<String, Object?>> nodes = await allNodes();
      expect(nodes.length, 2, reason: '同一路径的考点只该建一次，实际 ${nodes.length} 个');
    });

    test('111 题再导一次：全部判重，同样 < 1s', () async {
      await seedProfile();
      final List<int> bytes = utf8Bytes(bulkJson(111));
      await importQuestionsLocally(filename: 'bulk.json', bytes: bytes);

      final ImportLocalResult second = await importQuestionsLocally(
        filename: 'bulk.json',
        bytes: bytes,
      );
      expect(second.added, 0);
      expect(second.duplicated, 111);
      expect((await allQuestions()).length, 111, reason: '重复题不该被写第二遍');

      debugPrint('111 题二次导入（全判重）耗时：${second.elapsedMs}ms');
      expect(second.elapsedMs, lessThan(1000),
          reason: '111 题查重花了 ${second.elapsedMs}ms，超过 1s 预算');
    });

    test('111 题覆盖导入：覆盖 111 道（不是 0），失败 0 道', () async {
      await seedProfile();
      final List<int> bytes = utf8Bytes(bulkJson(111));
      await importQuestionsLocally(filename: 'bulk.json', bytes: bytes);

      final ImportLocalResult second = await importQuestionsLocally(
        filename: 'bulk.json',
        bytes: bytes,
        duplicateAction: kImportDuplicateOverwrite,
      );
      expect(second.error, isNull);
      expect(second.added, 0);
      expect(second.overwritten, 111,
          reason: '覆盖分支必须真实覆盖 111 道，而不是 0');
      expect(second.failed, 0,
          reason: '覆盖没有失败时不应计入 failed');
      expect(second.overwriteFailures, isEmpty);
      expect((await allQuestions()).length, 111,
          reason: '覆盖是原地更新，不该新增行');
    });

    test('listForManage / listDeletedByUser：按题型、软删精确过滤', () async {
      await seedProfile();
      final List<int> bytes = utf8Bytes(questionsJson());
      await importQuestionsLocally(filename: 'filter.json', bytes: bytes);

      final dynamic db = await LocalDb.instance.database;
      final QuestionDao dao = QuestionDao();

      // 全部三档：题型过滤只回 choice 那一道。
      final List<LocalQuestion> choice =
          await dao.listForManage(db, kDemoUserId, types: <String>['choice']);
      expect(choice.length, 1, reason: '题型过滤应只回 1 道 choice');
      expect(choice.first.type, 'choice');

      // 两个题型（或关系）。
      final List<LocalQuestion> twoTypes = await dao.listForManage(
        db,
        kDemoUserId,
        types: <String>['choice', 'multi'],
      );
      expect(twoTypes.length, 2, reason: '题型多选应回 choice + multi 两道');

      // 未删除档不回墓碑；已删除档起初为空。
      expect((await dao.listForManage(db, kDemoUserId)).length, 3);
      expect((await dao.listDeletedByUser(db, kDemoUserId)).isEmpty, isTrue);

      // 软删一道（直接写墓碑列，等价于 DAO 的删除语义）。
      final String targetId = choice.first.localId;
      await db.rawUpdate(
        'UPDATE questions SET deleted_at = ? WHERE local_id = ?',
        <Object?>[nowIso(), targetId],
      );

      final List<LocalQuestion> afterDelete =
          await dao.listForManage(db, kDemoUserId);
      expect(afterDelete.length, 2, reason: '软删后未删除档应少一道');
      final List<LocalQuestion> deleted =
          await dao.listDeletedByUser(db, kDemoUserId);
      expect(deleted.length, 1, reason: '已删除档应回 1 道墓碑');
      expect(deleted.first.localId, targetId);
    });

    test('批次聚合：按 import_filename 分组，软删后消失，整批软删生效', () async {
      await seedProfile();
      final List<int> bytes = utf8Bytes(questionsJson());
      await importQuestionsLocally(filename: 'batch-a.json', bytes: bytes);

      final dynamic db = await LocalDb.instance.database;
      final QuestionDao dao = QuestionDao();

      // 首次导入：一个虚拟批次，id/filename 都是文件名，题数 = 3。
      final batches = await dao.listImportBatchesByUser(db, kDemoUserId);
      expect(batches.length, 1);
      expect(batches.first.id, 'batch-a.json');
      expect(batches.first.filename, 'batch-a.json');
      expect(batches.first.questionCount, 3);
      expect(batches.first.createdAt, isNotNull);

      // 按文件名筛选只回该批次 3 道；不存在的文件名回空。
      final List<LocalQuestion> inBatch =
          await dao.listForManage(db, kDemoUserId, importFilename: 'batch-a.json');
      expect(inBatch.length, 3);
      expect(
        (await dao.listForManage(db, kDemoUserId, importFilename: 'nope.json')).isEmpty,
        isTrue,
      );

      // 整批软删：返回影响行数 3，聚合后该批次消失、题进「已删除」档。
      final int affected =
          await dao.archiveBatchByFilename(db, kDemoUserId, 'batch-a.json');
      expect(affected, 3);
      expect(await dao.listImportBatchesByUser(db, kDemoUserId), isEmpty);
      expect((await dao.listDeletedByUser(db, kDemoUserId)).length, 3);
      // 重复软删不再影响行（墓碑已被排除）。
      expect(
        await dao.archiveBatchByFilename(db, kDemoUserId, 'batch-a.json'),
        0,
      );
    });

  group('单题/批量删除 + 恢复（A）', () {
    test('archive / restore 按 localId 精确软删并恢复，影响行数如实返回', () async {
      await seedProfile();
      await importQuestionsLocally(
        filename: 'archive.json',
        bytes: utf8Bytes(questionsJson()),
      );
      final dynamic db = await LocalDb.instance.database;
      final dao = const QuestionDao();
      final List<LocalQuestion> all = await dao.listByUser(db, kDemoUserId);
      expect(all.length, 3);
      final String lid = all.first.localId;

      expect(await dao.archive(db, lid), 1);
      expect((await dao.listByUser(db, kDemoUserId)).length, 2);
      expect((await dao.listDeletedByUser(db, kDemoUserId)).length, 1);
      // 重复软删同一行 → 0（墓碑已被排除）。
      expect(await dao.archive(db, lid), 0);

      expect(await dao.restore(db, lid), 1);
      expect((await dao.listByUser(db, kDemoUserId)).length, 3);
      expect(await dao.listDeletedByUser(db, kDemoUserId), isEmpty);
      expect(await dao.restore(db, lid), 0);
    });

    test('getByIdentity 兼容 local_id 与 server_id 两套 id 空间', () async {
      await seedProfile();
      await importQuestionsLocally(
        filename: 'identity.json',
        bytes: utf8Bytes(questionsJson()),
      );
      final dynamic db = await LocalDb.instance.database;
      final dao = const QuestionDao();
      final LocalQuestion q = (await dao.listByUser(db, kDemoUserId)).first;
      expect((await dao.getByIdentity(db, q.localId))?.localId, q.localId);
      expect(await dao.getByIdentity(db, 'not-exist'), isNull);
    });
  });

  group('练习双 id 匹配（B）', () {
    test('listForPractice / countForPractice 的 subjectAltId 命中第二套 id', () async {
      await seedProfile();
      final dynamic db = await LocalDb.instance.database;
      final String localSubjectId = newLocalId();
      final String wireSubjectId = 'cloud-subject-123';
      await LocalDaos.subjects.insert(db, <String, Object?>{
        Col.localId: localSubjectId,
        Col.serverId: wireSubjectId,
        Col.syncState: SyncState.synced,
        'exam_profile_id': 'profile-test-1',
        'name': '双id科目',
        Col.createdAt: nowIso(),
        Col.updatedAt: nowIso(),
        Col.version: 1,
      });
      await db.insert('questions', <String, Object?>{
        Col.localId: newLocalId(),
        Col.serverId: null,
        Col.syncState: SyncState.synced,
        Col.userId: kDemoUserId,
        'content_hash': 'dual-id-subject-hash',
        'subject_id': localSubjectId,
        'type': 'choice',
        'stem': '双id测试题',
        Col.createdAt: nowIso(),
        Col.updatedAt: nowIso(),
        Col.version: 1,
      });
      final dao = const QuestionDao();
      expect(
        await dao.countForPractice(
          db,
          userId: kDemoUserId,
          subjectId: localSubjectId,
          subjectAltId: wireSubjectId,
        ),
        1,
      );
      expect(
        (await dao.listForPractice(
          db,
          userId: kDemoUserId,
          subjectId: localSubjectId,
          subjectAltId: wireSubjectId,
        )).length,
        1,
      );
    });
  });

  group('科目/考点去重（C）', () {
    test('重复导入同科目同考点不新建', () async {
      await seedProfile();
      final String json = jsonEncode([
        <String, Object?>{
          'type': 'choice',
          'stem': '去重题A',
          'options': <String>['A. 1', 'B. 2'],
          'answer': 'A',
          'subject': '行测',
          'node': '数量关系/工程问题',
        },
      ]);
      final first = await importQuestionsLocally(
        filename: 'dedup.json',
        bytes: utf8Bytes(json),
      );
      expect(first.added, 1);
      // 通过 JOIN exam_profiles 按 user_id 数科目（subjects 没有 user_id 列）。
      final dynamic dbCount1 = await LocalDb.instance.database;
      final List<Map<String, Object?>> subjectRows1 = await dbCount1.rawQuery(
        'SELECT COUNT(*) AS n FROM subjects s '
        'JOIN exam_profiles p ON p.local_id = s.exam_profile_id '
        'WHERE p.user_id = ?',
        <Object?>[kDemoUserId],
      );
      final int subjectCount1 = (subjectRows1.first['n'] as int?) ?? 0;
      final int nodeCount1 = (await allNodes()).length;
      final second = await importQuestionsLocally(
        filename: 'dedup.json',
        bytes: utf8Bytes(json),
      );
      expect(second.duplicated, 1);
      expect(second.added, 0);
      // 通过 JOIN exam_profiles 按 user_id 数科目（subjects 没有 user_id 列）。
      final dynamic dbCount2 = await LocalDb.instance.database;
      final List<Map<String, Object?>> subjectRows2 = await dbCount2.rawQuery(
        'SELECT COUNT(*) AS n FROM subjects s '
        'JOIN exam_profiles p ON p.local_id = s.exam_profile_id '
        'WHERE p.user_id = ?',
        <Object?>[kDemoUserId],
      );
      final int subjectCount2 = (subjectRows2.first['n'] as int?) ?? 0;
      expect(
        subjectCount2,
        subjectCount1,
      );
      expect((await allNodes()).length, nodeCount1);

    });

    // m59429 批次2（问题4）：from_file 模式下界面所选科目作为兜底。
    test('from_file + 文件里科目名为空 → 兜底到所选科目（不是 null）', () async {
      final String profileId = await seedProfile();
      // 本地新建科目的形态：server_id 为 null，local_id 是随机串。
      await seedSubject(profileId, '英语', localId: 'subject-en-local');

      final ImportLocalResult result = await importQuestionsLocally(
        filename: 'q.json',
        bytes: utf8Bytes(questionsJson(subject: '')),
        subjectId: 'subject-en-local',
      );
      expect(result.added, 3);
      for (final Map<String, Object?> row in await allQuestions()) {
        expect(row['subject_id'], 'subject-en-local',
            reason: '文件里没写科目名时应兜底到界面所选科目');
      }
      expect(result.subjectMatches.single.subjectId, 'subject-en-local');
      expect(result.subjectMatches.single.name, '英语');
      expect(result.unmatchedSubjects, isEmpty);
      expect(result.subjectMatch, isNull, reason: 'from_file 不算 uniform');
    });

    test('from_file + 文件里科目名匹配不到 → 兜底到所选科目，不建「未分类」', () async {
      final String profileId = await seedProfile();
      await seedSubject(profileId, '行测', localId: 'subject-xc-local');

      final ImportLocalResult result = await importQuestionsLocally(
        filename: 'q.json',
        bytes: utf8Bytes(questionsJson(subject: '时政')),
        subjectId: 'subject-xc-local',
      );
      expect(result.added, 3);
      for (final Map<String, Object?> row in await allQuestions()) {
        expect(row['subject_id'], 'subject-xc-local');
      }
      final dynamic db = await LocalDb.instance.database;
      final List<Map<String, Object?>> fallback = await db.query(
        'subjects',
        where: 'name = ?',
        whereArgs: <Object?>[kImportFallbackSubjectName],
      );
      expect(fallback, isEmpty, reason: '有界面所选科目兜底，不该再造「未分类」');
      expect(result.unmatchedSubjects, isEmpty);
      expect(result.subjectMatches.single.subjectId, 'subject-xc-local');
    });

    test('from_file + 所选 subjectId 是 wire 形态（server_id）也能解析到 local_id', () async {
      final String profileId = await seedProfile();
      await seedSubject(profileId, '英语', localId: 'subject-en-local');
      // 模拟云端同步下来的科目：local_id=server_id=云端 id（或不同 local）。
      await LocalDaos.subjects.update(
        await LocalDb.instance.database,
        'subject-en-local',
        <String, Object?>{'server_id': 'cloud-subject-en'},
      );

      final ImportLocalResult result = await importQuestionsLocally(
        filename: 'q.json',
        bytes: utf8Bytes(questionsJson(subject: '')),
        subjectId: 'cloud-subject-en',
      );
      expect(result.added, 3);
      for (final Map<String, Object?> row in await allQuestions()) {
        expect(row['subject_id'], 'subject-en-local',
            reason: 'questions.subject_id 必须写 subjects.local_id，不是 wire id');
      }
      expect(result.subjectMatches.single.subjectId, 'subject-en-local');
    });

    test('from_file + 所选科目没有传入 → 旧行为不变（未匹配到 → 未分类）', () async {
      await seedProfile();
      final ImportLocalResult result = await importQuestionsLocally(
        filename: 'q.json',
        bytes: utf8Bytes(questionsJson(subject: '不存在')),
      );
      expect(result.added, 3);
      final dynamic db = await LocalDb.instance.database;
      final List<Map<String, Object?>> fallback = await db.query(
        'subjects',
        where: 'name = ?',
        whereArgs: <Object?>[kImportFallbackSubjectName],
      );
      expect(fallback.length, 1);
    });

    test('from_file + 文件里名字能匹配到别的科目 → 仍按文件（所选科目只是兜底）', () async {
      final String profileId = await seedProfile();
      await seedSubject(profileId, '数学', localId: 'subject-math');
      await seedSubject(profileId, '英语', localId: 'subject-en');

      final ImportLocalResult result = await importQuestionsLocally(
        filename: 'q.json',
        bytes: utf8Bytes(questionsJson(subject: '数学')),
        subjectId: 'subject-en',
      );
      expect(result.added, 3);
      for (final Map<String, Object?> row in await allQuestions()) {
        expect(row['subject_id'], 'subject-math');
      }
    });

    test('from_file + subjectId 指向不存在的科目 + 空名 → 落到「未分类」（m61546）', () async {
      final String profileId = await seedProfile();
      await seedSubject(profileId, '数学', localId: 'subject-math');

      final ImportLocalResult result = await importQuestionsLocally(
        filename: 'q.json',
        bytes: utf8Bytes(questionsJson(subject: '')),
        subjectId: 'not-exist-id',
      );
      // subjectId 解析不到 → 空名走 createFallback 的「未分类」，不再留 null。
      expect(result.added, 3);
      final dynamic db = await LocalDb.instance.database;
      final List<Map<String, Object?>> fallback = await db.query(
        'subjects',
        where: 'name = ?',
        whereArgs: <Object?>[kImportFallbackSubjectName],
      );
      expect(fallback.length, 1, reason: '未分类只建一次');
      final String fallbackId = fallback.single['local_id']! as String;
      for (final Map<String, Object?> row in await allQuestions()) {
        expect(row['subject_id'], fallbackId);
      }
    });

    test('previewImportLocally 与正式导入口径一致（空名兜底）', () async {
      final String profileId = await seedProfile();
      await seedSubject(profileId, '英语', localId: 'subject-en');
      final String json = questionsJson(subject: '');

      final ImportLocalPreview preview = await previewImportLocally(
        filename: 'q.json',
        bytes: utf8Bytes(json),
        subjectId: 'subject-en',
      );
      final ImportLocalResult result = await importQuestionsLocally(
        filename: 'q.json',
        bytes: utf8Bytes(json),
        subjectId: 'subject-en',
      );
      expect(preview.newCount, 3);
      expect(preview.subjectCounts.length, result.subjectMatches.length);
      expect(preview.subjectCounts.single.subjectId, 'subject-en');
      expect(preview.subjectCounts.single.count, 3);
      expect(preview.unmatchedSubjects, isEmpty);
      expect(preview.unmatchedSubjects.length, result.unmatchedSubjects.length);
    });

    test('preview 不写库：兜底科目在预检阶段不产生副作用', () async {
      final String profileId = await seedProfile();
      await seedSubject(profileId, '行测', localId: 'subject-xc');
      final dynamic db = await LocalDb.instance.database;
      final int before =
          (await db.query('subjects') as List<Map<String, Object?>>).length;

      final ImportLocalPreview preview = await previewImportLocally(
        filename: 'q.json',
        bytes: utf8Bytes(questionsJson(subject: '时政')),
        subjectId: 'subject-xc',
      );
      expect(preview.newCount, 3);
      expect(preview.subjectCounts.single.name, '行测');
      expect(preview.unmatchedSubjects, isEmpty);
      final int after =
          (await db.query('subjects') as List<Map<String, Object?>>).length;
      expect(after, before);
      expect(await allQuestions(), isEmpty);
    });

    test('preview + subjectId 解析不到 → 不崩溃，未匹配仍如实上报', () async {
      final String profileId = await seedProfile();
      await seedSubject(profileId, '行测', localId: 'subject-xc');
      final ImportLocalPreview preview = await previewImportLocally(
        filename: 'q.json',
        bytes: utf8Bytes(questionsJson(subject: '时政')),
        subjectId: 'not-exist-id',
      );
      expect(preview.newCount, 3);
      expect(preview.subjectCounts.single.name, '时政');
      expect(preview.unmatchedSubjects, <String>['时政']);
    });

    // ── m61546：三档模糊匹配 + 空名「未分类」兜底 ─────────────────────────
    test('m61546 contains 档：本地「时政要点」命中文件里的「时政」', () async {
      final String profileId = await seedProfile();
      await seedSubject(profileId, '时政要点', localId: 'subject-shizheng');

      final ImportLocalResult result = await importQuestionsLocally(
        filename: 'q.json',
        bytes: utf8Bytes(questionsJson(subject: '时政')),
      );
      expect(result.added, 3);
      for (final Map<String, Object?> row in await allQuestions()) {
        expect(row['subject_id'], 'subject-shizheng');
      }
      expect(result.subjectMatches.single.subjectId, 'subject-shizheng');
      expect(result.subjectMatches.single.created, isFalse);
      expect(result.unmatchedSubjects, isEmpty);
    });

    test('m61546 contained 档：文件里的名字包含本地「时政」→ 命中本地', () async {
      final String profileId = await seedProfile();
      await seedSubject(profileId, '时政', localId: 'subject-shizheng');

      final ImportLocalResult result = await importQuestionsLocally(
        filename: 'q.json',
        bytes: utf8Bytes(questionsJson(subject: '时政热点专题')),
      );
      expect(result.added, 3);
      for (final Map<String, Object?> row in await allQuestions()) {
        expect(row['subject_id'], 'subject-shizheng');
      }
    });

    test('m61546 三档同档取名字最短者（与云端 shortest 一致）', () async {
      final String profileId = await seedProfile();
      await seedSubject(profileId, '时政热点', localId: 'subject-short');
      await seedSubject(profileId, '时政热点专题精讲', localId: 'subject-long');

      final ImportLocalResult result = await importQuestionsLocally(
        filename: 'q.json',
        bytes: utf8Bytes(questionsJson(subject: '时政')),
      );
      expect(result.added, 3);
      for (final Map<String, Object?> row in await allQuestions()) {
        expect(row['subject_id'], 'subject-short');
      }
    });

    test('m61546 精确匹配优先于模糊（exact > contains）', () async {
      final String profileId = await seedProfile();
      await seedSubject(profileId, '时政', localId: 'subject-exact');
      await seedSubject(profileId, '时政要点', localId: 'subject-long');

      final ImportLocalResult result = await importQuestionsLocally(
        filename: 'q.json',
        bytes: utf8Bytes(questionsJson(subject: '时政')),
      );
      expect(result.added, 3);
      for (final Map<String, Object?> row in await allQuestions()) {
        expect(row['subject_id'], 'subject-exact');
      }
    });

    test('m61546 空名无 selected → 走「未分类」，并自动建两级考点', () async {
      final String profileId = await seedProfile();
      await seedSubject(profileId, '行测', localId: 'subject-xc');

      final ImportLocalResult result = await importQuestionsLocally(
        filename: 'q.json',
        bytes: utf8Bytes(questionsJson(subject: '', node: '党建知识/性质宗旨理想')),
      );
      expect(result.added, 3);
      final dynamic db = await LocalDb.instance.database;
      final List<Map<String, Object?>> fallback = await db.query(
        'subjects',
        where: 'name = ?',
        whereArgs: <Object?>[kImportFallbackSubjectName],
      );
      expect(fallback.length, 1);
      final String fallbackId = fallback.single['local_id']! as String;
      for (final Map<String, Object?> row in await allQuestions()) {
        expect(row['subject_id'], fallbackId);
      }
      final List<Map<String, Object?>> nodes = await allNodes();
      expect(nodes.length, 2, reason: '党建知识 → 性质宗旨理想 两级都要建');
      expect(nodes.map((Map<String, Object?> r) => r['title']).toSet(),
          <String>{'党建知识', '性质宗旨理想'});
      for (final Map<String, Object?> node in nodes) {
        expect(node['subject_id'], fallbackId);
      }
    });

    test('m61546 preview：模糊命中与正式导入口径一致（不再误报未匹配）', () async {
      final String profileId = await seedProfile();
      await seedSubject(profileId, '时政要点', localId: 'subject-shizheng');

      final ImportLocalPreview preview = await previewImportLocally(
        filename: 'q.json',
        bytes: utf8Bytes(questionsJson(subject: '时政')),
      );
      expect(preview.newCount, 3);
      expect(preview.subjectCounts.single.name, '时政');
      expect(preview.subjectCounts.single.subjectId, 'subject-shizheng');
      expect(preview.unmatchedSubjects, isEmpty);
    });

    test('m61546 preview：空名无 selected → 归「未分类」组且不误报未匹配', () async {
      final String profileId = await seedProfile();
      await seedSubject(profileId, '行测', localId: 'subject-xc');

      final ImportLocalPreview preview = await previewImportLocally(
        filename: 'q.json',
        bytes: utf8Bytes(questionsJson(subject: '')),
      );
      expect(preview.newCount, 3);
      expect(preview.subjectCounts.single.name, kImportFallbackSubjectName);
      expect(preview.unmatchedSubjects, isEmpty);
    });
  });

  // ── T4：subject_id 分布聚合 + 结果页科目行文案（纯函数，不碰 SQLite/网络）──
  group('T4 subject_id 分布聚合', () {
    test('null / 空 subjectId 落进同一个「null」桶且题数累加', () {
      final Map<String, int> counts = summarizeSubjectIdDistribution(<
          ImportLocalSubjectCount>[
        const ImportLocalSubjectCount(name: '未分类', count: 3),
        const ImportLocalSubjectCount(subjectId: '', name: '未分类', count: 2),
        const ImportLocalSubjectCount(subjectId: 'abc', name: '数学', count: 1),
      ]);
      // P0.3 的核心回归：null 桶不再被 continue 吞掉，而是显式出现在日志。
      expect(counts['null'], 5);
      expect(counts['abc'], 1);
      expect(counts.length, 2);
    });

    test('长 subject_id 只留前 8 位，同前缀的桶合并累加', () {
      final Map<String, int> counts = summarizeSubjectIdDistribution(<
          ImportLocalSubjectCount>[
        const ImportLocalSubjectCount(
          subjectId: '11111111-1111-4111-8111-111111111111',
          name: '数学',
          count: 4,
        ),
        const ImportLocalSubjectCount(
          subjectId: '11111111-2222-4222-8222-222222222222',
          name: '数学二',
          count: 6,
        ),
      ]);
      expect(counts, <String, int>{'11111111': 10});
    });

    test('短 subject_id（≤8 位）原样保留，不与 null 桶混淆', () {
      final Map<String, int> counts = summarizeSubjectIdDistribution(<
          ImportLocalSubjectCount>[
        const ImportLocalSubjectCount(subjectId: 'sub-01', name: '语文', count: 2),
        const ImportLocalSubjectCount(name: '未分类', count: 7),
      ]);
      expect(counts, <String, int>{'sub-01': 2, 'null': 7});
    });
  });

  group('T4 结果页科目行文案', () {
    test('subjectId 为 null / 空 → 「未归属（N）」，与「未分类」明确区分', () {
      expect(
        importSubjectRowLabel(
          const ImportLocalSubjectCount(name: '未分类', count: 3),
        ),
        '未归属（3）',
      );
      expect(
        importSubjectRowLabel(
          const ImportLocalSubjectCount(subjectId: '', name: '未分类', count: 8),
        ),
        '未归属（8）',
      );
      // 真「未分类」科目行（subjectId 非空、名字空）不能被误标成未归属。
      expect(
        importSubjectRowLabel(
          const ImportLocalSubjectCount(subjectId: 'subject-x', name: '', count: 3),
        ),
        kImportFallbackSubjectName,
      );
    });

    test('正常科目显示名字，本次新建追加「（本次新建）」', () {
      expect(
        importSubjectRowLabel(
          const ImportLocalSubjectCount(
            subjectId: 'subject-math',
            name: '数学',
            count: 5,
          ),
        ),
        '数学',
      );
      expect(
        importSubjectRowLabel(
          const ImportLocalSubjectCount(
            subjectId: 'subject-new',
            name: '物理',
            count: 1,
            created: true,
          ),
        ),
        '物理（本次新建）',
      );
    });
  });

  });
}
