// 练习「本地抽题 + 本地汇总」的单元测试（任务 D1）。
//
// 为什么用 FFI 而不是 mock：`pickPracticeQuestions` 的价值有一半在 SQL 上
// （`knowledge_node_id` 优先于 `subject_id`、`mine` 必须带 `is_official = 0`、
// `all` 是并集而不是交集、随机抽题按 `available` 截断）。这些条件写在
// `QuestionDao.listForPractice` / `countForPractice` 的 WHERE 里，只有真跑
// SQLite 才验得到；把 DAO mock 掉就只剩「函数被调用了」。
//
// 为什么每个用例一个临时库文件而不是 `inMemoryDatabasePath`：
// 与 `local_db_test.dart` 保持同一套搭法（[LocalDb] 是单例全局状态，
// 内存库在 `close()` 之后行为依赖 sqflite_common_ffi 的实现细节），
// 复用同一套 setUp/tearDown 能少踩一次「上一个用例的脏数据」。
//
// 覆盖范围（对应任务书验收项）：
//   1. source = mine / public / all 三种来源的筛选口径；
//   2. knowledgeNodeId 优先于 subjectId（范围收窄）；
//   3. available < count → insufficient == true 且 items.length == available；
//   4. LocalQuestion → LocalPracticeQuestion 的映射（id / serverId / isLocalOnly）；
//   5. submitPracticeLocally 的三态汇总与 accuracy 口径（一位小数百分比）。

import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:tillroad_app/api/practice_api.dart';
import 'package:tillroad_app/local/dao/dao_base.dart';
import 'package:tillroad_app/local/dao/question_dao.dart';
import 'package:tillroad_app/local/local_db.dart';
import 'package:tillroad_app/local/local_practice.dart';
import 'package:tillroad_app/local/local_queries.dart';

void main() {
  setUpAll(() {
    // sqflite 在 `flutter test` 的宿主环境没有平台实现，必须桥到宿主 sqlite3。
    sqfliteFfiInit();
    LocalDb.debugFactoryOverride = databaseFactoryFfi;
  });

  late Directory tempDir;
  late String dbPath;

  setUp(() async {
    tempDir = await Directory.systemTemp.createTemp('tillroad_practice_test_');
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

  // ── 测试数据 ──────────────────────────────────────────────────────────────
  // 用户维度在本文件中只有两个：我（[kMe]）与「别人」（[kOther]）。
  // 别人的私有题只用于证明 `mine` / `all` 都不会把它抽出来。
  const String kMe = 'user-me';
  const String kOther = 'user-other';
  const String kSubject = 'subject-1';
  const String kNodeA = 'node-A';
  const String kNodeB = 'node-B';

  const List<LocalQuestionOption> kOptions = <LocalQuestionOption>[
    LocalQuestionOption(key: 'A', text: '选项 A'),
    LocalQuestionOption(key: 'B', text: '选项 B'),
    LocalQuestionOption(key: 'C', text: '选项 C'),
    LocalQuestionOption(key: 'D', text: '选项 D'),
  ];

  /// 造一道本地题。
  ///
  /// 只把本文件关心的字段暴露成参数；其余（`batch_id` / `tags` / `difficulty`）
  /// 保持默认值 —— 抽题 SQL 不看它们，写死反而掩盖「查询条件漏加/多加」的 bug。
  LocalQuestion makeQuestion({
    required String localId,
    String? serverId,
    String userId = kMe,
    bool official = false,
    String? subjectId = kSubject,
    String? nodeId,
    String type = 'choice',
    String? answer = 'A',
    bool isSubjective = false,
    List<LocalQuestionOption> options = kOptions,
  }) {
    final String now = nowIso();
    return LocalQuestion(
      localId: localId,
      serverId: serverId,
      userId: userId,
      subjectId: subjectId,
      knowledgeNodeId: nodeId,
      type: type,
      stem: '题干 $localId',
      options: options,
      answer: answer,
      isSubjective: isSubjective,
      isOfficial: official,
      // `content_hash` 是 NOT NULL；同一用户内同 hash 理论上唯一，
      // 但索引不是 UNIQUE，这里用 localId 派生保证互不相同即可。
      contentHash: 'hash-$localId',
      createdAt: now,
      updatedAt: now,
    );
  }

  /// 建一份标准题库：
  ///   · 我的私有题 3 道：2 道在 [kNodeA]、1 道在 [kNodeB]（都无 serverId）；
  ///   · 官方题 3 道（有 serverId）：2 道在 [kNodeA]、1 道在 [kNodeB]；
  ///   · 别人的私有题 1 道在 [kNodeA]（任何来源都不该抽到）。
  Future<void> seed() async {
    final Database db = await LocalDb.instance.database;
    const QuestionDao dao = QuestionDao();
    await dao.insertQuestions(db, <LocalQuestion>[
      makeQuestion(localId: 'mine-a1', nodeId: kNodeA),
      makeQuestion(localId: 'mine-a2', nodeId: kNodeA),
      makeQuestion(localId: 'mine-b1', nodeId: kNodeB),
      makeQuestion(localId: 'off-a1', serverId: 'srv-off-a1', official: true, nodeId: kNodeA),
      makeQuestion(localId: 'off-a2', serverId: 'srv-off-a2', official: true, nodeId: kNodeA),
      makeQuestion(localId: 'off-b1', serverId: 'srv-off-b1', official: true, nodeId: kNodeB),
      makeQuestion(localId: 'other-a1', userId: kOther, nodeId: kNodeA),
    ]);
  }

  /// 抽到的题按 `localId` 取集合，方便断言「抽到的是哪几道」而不依赖顺序
  /// （`ORDER BY RANDOM()` 每次顺序都不同）。
  Set<String> localIdsOf(LocalPracticePick pick) =>
      pick.items.map((LocalPracticeQuestion q) => q.localId).toSet();

  // ── 1. 来源筛选 ───────────────────────────────────────────────────────────
  group('抽题来源', () {
    test('mine：只抽自己的私有题，官方题与别人的题都不出现', () async {
      await seed();
      final LocalPracticePick pick = await pickPracticeQuestions(
        userId: kMe,
        count: 10,
        source: LocalQuestionSource.mine,
      );

      // 6 是官方 + 我的私有题总数，4 是「我的私有题 3 + 别人的 1」；
      // 只有 3 才是 mine 的正确口径。
      expect(pick.available, 3);
      expect(pick.items.length, 3);
      // 要 10 道但范围里只有 3 道 → 仍然把 3 道全给出，同时标记 insufficient，
      // 由配置页弹「只有 3 道，是否按 3 道开始？」。
      expect(pick.insufficient, isTrue, reason: '要 10 道只有 3 道，必须提示不足而不是静默少给');
      expect(
        localIdsOf(pick),
        <String>{'mine-a1', 'mine-a2', 'mine-b1'},
        reason: 'mine 必须带 is_official = 0，且不能混进别人的题',
      );
      for (final LocalPracticeQuestion item in pick.items) {
        expect(item.question.isMine, isTrue, reason: '私有题 isMine 应为 true');
        expect(item.serverId, isNull, reason: '这几道题都没上传过云端');
        expect(item.isLocalOnly, isTrue);
      }
    });

    test('public：只抽 is_official = 1 的题', () async {
      await seed();
      final LocalPracticePick pick = await pickPracticeQuestions(
        userId: kMe,
        count: 10,
        source: LocalQuestionSource.public,
      );

      expect(pick.available, 3);
      expect(
        localIdsOf(pick),
        <String>{'off-a1', 'off-a2', 'off-b1'},
        reason: 'public 只按 is_official 筛，不按 user_id',
      );
      for (final LocalPracticeQuestion item in pick.items) {
        expect(item.question.isMine, isFalse, reason: '官方题不该显示「我的题」操作');
        expect(item.serverId, isNotNull, reason: '官方题是从云端下来的，必有 server_id');
        expect(item.isLocalOnly, isFalse);
      }
    });

    test('all：我的私有题与官方题都可能出现，别人的题仍被排除', () async {
      await seed();
      final LocalPracticePick pick = await pickPracticeQuestions(
        userId: kMe,
        count: 10,
        source: LocalQuestionSource.all,
      );

      expect(pick.available, 6, reason: '3 道我的 + 3 道官方；别人的 1 道不算');
      expect(
        localIdsOf(pick),
        <String>{'mine-a1', 'mine-a2', 'mine-b1', 'off-a1', 'off-a2', 'off-b1'},
      );
      expect(
        pick.hasLocalOnlyQuestions,
        isTrue,
        reason: '这轮里有 serverId 为 null 的题 → 提交时整轮跳过上传',
      );
    });

    test('all：全是官方题时 hasLocalOnlyQuestions 为 false', () async {
      final Database db = await LocalDb.instance.database;
      await const QuestionDao().insertQuestions(db, <LocalQuestion>[
        makeQuestion(localId: 'off-1', serverId: 'srv-1', official: true, nodeId: kNodeA),
        makeQuestion(localId: 'off-2', serverId: 'srv-2', official: true, nodeId: kNodeA),
      ]);

      final LocalPracticePick pick = await pickPracticeQuestions(
        userId: kMe,
        count: 10,
        source: LocalQuestionSource.all,
      );
      expect(pick.items.length, 2);
      expect(pick.hasLocalOnlyQuestions, isFalse, reason: '两道都有 server_id，可以上传');
    });
  });

  // ── 2. 范围：knowledgeNodeId 优先 ─────────────────────────────────────────
  group('抽题范围', () {
    test('同时给 subjectId 与 knowledgeNodeId 时按考点收窄', () async {
      await seed();
      final LocalPracticePick pick = await pickPracticeQuestions(
        userId: kMe,
        subjectId: kSubject,
        knowledgeNodeId: kNodeB,
        count: 10,
        source: LocalQuestionSource.all,
      );

      // kNodeB 上只有 1 道我的 + 1 道官方 = 2；若退回按 subject 筛会是 6。
      expect(pick.available, 2);
      expect(
        localIdsOf(pick),
        <String>{'mine-b1', 'off-b1'},
        reason: 'knowledgeNodeId 必须优先于 subjectId',
      );
    });

    test('只给 subjectId 时抽整个科目', () async {
      await seed();
      final LocalPracticePick pick = await pickPracticeQuestions(
        userId: kMe,
        subjectId: kSubject,
        count: 10,
        source: LocalQuestionSource.all,
      );
      expect(pick.available, 6);
      expect(pick.items.length, 6);
    });

    test('subjectId 传云端 server_id 时解析回本地 id 再抽题', () async {
      await seed();
      final Database db = await LocalDb.instance.database;
      // 模拟配置页下拉：科目有 server_id，下拉 id 取 server_id ?? local_id；
      // 而题的 subject_id 存的是本地 local_id。
      const String serverSubjectId = 'srv-subject-1';
      await db.insert('subjects', <String, Object?>{
        'local_id': kSubject,
        'server_id': serverSubjectId,
        'sync_state': 0,
        'exam_profile_id': 'profile-1',
        'name': '测试科目',
        'created_at': nowIso(),
        'updated_at': nowIso(),
        'version': 1,
      });

      final LocalPracticePick pick = await pickPracticeQuestions(
        userId: kMe,
        subjectId: serverSubjectId, // 传的是云端 id，不是题里的本地 id
        count: 10,
        source: LocalQuestionSource.all,
      );
      expect(pick.available, 6,
          reason: 'server_id 必须解析回 local_id，否则 0 命中回落云端');
      expect(pick.items.length, 6);
    });

    test('都不给时抽全库（仍按来源筛）', () async {
      await seed();
      final LocalPracticePick pick = await pickPracticeQuestions(
        userId: kMe,
        count: 10,
        source: LocalQuestionSource.mine,
      );
      expect(pick.available, 3);
    });

    test('范围里没有题：available == 0，items 为空，requested 保留', () async {
      await seed();
      final LocalPracticePick pick = await pickPracticeQuestions(
        userId: kMe,
        knowledgeNodeId: 'node-none',
        count: 20,
        source: LocalQuestionSource.all,
      );

      expect(pick.isEmpty, isTrue);
      expect(pick.available, 0);
      expect(pick.items, isEmpty);
      expect(pick.requested, 20, reason: '页面要靠 requested 判断是「要的比有的多」还是「根本没有」');
      expect(pick.hasLocalOnlyQuestions, isFalse);
    });
  });

  // ── 3. 题量不足 ───────────────────────────────────────────────────────────
  group('题量不足', () {
    test('available < count → insufficient 且按 available 抽', () async {
      await seed();
      final LocalPracticePick pick = await pickPracticeQuestions(
        userId: kMe,
        knowledgeNodeId: kNodeB,
        count: 10,
        source: LocalQuestionSource.mine,
      );

      expect(pick.available, 1);
      expect(pick.items.length, 1, reason: '不够就按 available 抽，不是抛错也不是空结果');
      expect(pick.requested, 10);
      expect(pick.insufficient, isTrue, reason: '配置页据此弹「只有 N 道，是否按 N 道开始？」');
    });

    test('available == count 时不算不足', () async {
      await seed();
      final LocalPracticePick pick = await pickPracticeQuestions(
        userId: kMe,
        knowledgeNodeId: kNodeB,
        count: 1,
        source: LocalQuestionSource.mine,
      );
      expect(pick.available, 1);
      expect(pick.items.length, 1);
      expect(pick.insufficient, isFalse);
    });

    test('count <= 0 当「不要题」处理，但仍回报 available', () async {
      await seed();
      final LocalPracticePick pick = await pickPracticeQuestions(
        userId: kMe,
        count: 0,
        source: LocalQuestionSource.all,
      );
      expect(pick.items, isEmpty);
      expect(pick.available, 6, reason: 'available 是范围题量，与 count 无关');
      expect(pick.requested, 0);
    });

    test('随机抽题不重复：抽 3 道拿到的就是 3 个不同 localId', () async {
      await seed();
      final LocalPracticePick pick = await pickPracticeQuestions(
        userId: kMe,
        count: 3,
        source: LocalQuestionSource.all,
      );
      expect(pick.items.length, 3);
      expect(localIdsOf(pick).length, 3);
    });
  });

  // ── 4. 映射：本地身份 vs 云端身份 ─────────────────────────────────────────
  group('LocalPracticeQuestion 映射', () {
    test('有 serverId 的题：id 用云端 uuid，isLocalOnly 为 false', () async {
      await seed();
      final LocalPracticePick pick = await pickPracticeQuestions(
        userId: kMe,
        knowledgeNodeId: kNodeB,
        count: 10,
        source: LocalQuestionSource.public,
      );
      expect(pick.items, hasLength(1));
      final LocalPracticeQuestion item = pick.items.single;
      expect(item.localId, 'off-b1');
      expect(item.serverId, 'srv-off-b1');
      expect(item.question.id, 'srv-off-b1', reason: '能上传时 id 就是云端 uuid');
      expect(item.isLocalOnly, isFalse);
    });

    test('没有 serverId 的题：id 兜底用 localId，且不落空', () async {
      await seed();
      final LocalPracticePick pick = await pickPracticeQuestions(
        userId: kMe,
        knowledgeNodeId: kNodeB,
        count: 10,
        source: LocalQuestionSource.mine,
      );
      final LocalPracticeQuestion item = pick.items.single;
      expect(item.serverId, isNull);
      expect(item.question.id, 'mine-b1', reason: 'id 为空的题会让结果页全部匹配失败');
      expect(item.question.id, isNotEmpty);
      expect(item.isLocalOnly, isTrue);
    });

    test('题面字段与判分依据一起搬过来（stem/options/answer/hasAnswer）', () async {
      final Database db = await LocalDb.instance.database;
      await const QuestionDao().insertQuestions(db, <LocalQuestion>[
        makeQuestion(localId: 'fill-1', nodeId: kNodeA, type: 'fill', answer: '张江模力社区',
            options: const <LocalQuestionOption>[]),
        makeQuestion(localId: 'essay-1', nodeId: kNodeA, type: 'essay', answer: null,
            isSubjective: true, options: const <LocalQuestionOption>[]),
      ]);

      final LocalPracticePick pick = await pickPracticeQuestions(
        userId: kMe,
        count: 10,
        source: LocalQuestionSource.mine,
        requireAnswer: false, // 本例验证字段映射，essay-1 无标准答案也要能抽到
      );
      final Map<String, LocalPracticeQuestion> byId = <String, LocalPracticeQuestion>{
        for (final LocalPracticeQuestion q in pick.items) q.localId: q,
      };

      final PracticeQuestion fill = byId['fill-1']!.question;
      expect(fill.type, 'fill');
      expect(fill.answer, '张江模力社区');
      expect(fill.hasAnswer, isTrue, reason: '有答案 → 作答页本地自动判分');
      expect(fill.wantsFreeText, isTrue, reason: 'fill 是文本作答，不是选项点击');
      expect(fill.options, isEmpty);

      final PracticeQuestion essay = byId['essay-1']!.question;
      expect(essay.isSubjective, isTrue);
      expect(essay.hasAnswer, isFalse, reason: '无标准答案 → 只能自评（isCorrect 记 null）');
    });
  });

  // ── 5. 本地汇总 ───────────────────────────────────────────────────────────
  group('本地汇总', () {
    PracticeLocalAnswer answer(bool? isCorrect) => PracticeLocalAnswer(
          questionId: 'q-${isCorrect.toString()}',
          isCorrect: isCorrect,
          hasAnswer: isCorrect != null,
        );

    test('2 对 1 错 1 未判定 → total 4，accuracy 50.0', () async {
      final LocalPracticeSubmit s = await submitPracticeLocally(
        answers: <PracticeLocalAnswer>[
          answer(true),
          answer(true),
          answer(false),
          answer(null),
        ],
      );

      expect(s.total, 4);
      expect(s.correct, 2);
      expect(s.wrong, 1);
      expect(s.unjudged, 1);
      expect(s.accuracy, 50.0, reason: '口径与后端一致：round(2 / 4 * 1000) / 10');
    });

    test('正确率保留一位小数：2 对 1 错 → 66.7', () async {
      final LocalPracticeSubmit s = await submitPracticeLocally(
        answers: <PracticeLocalAnswer>[answer(true), answer(true), answer(false)],
      );
      // 2 / 3 * 1000 = 666.67 → round = 667 → 66.7（不是 66.666…）
      expect(s.accuracy, 66.7);
    });

    test('全部未判定：accuracy 为 0.0 而不是 NaN', () async {
      final LocalPracticeSubmit s = await submitPracticeLocally(
        answers: <PracticeLocalAnswer>[answer(null), answer(null)],
      );
      expect(s.total, 2);
      expect(s.correct, 0);
      expect(s.wrong, 0);
      expect(s.unjudged, 2);
      expect(s.accuracy, 0.0);
    });

    test('空作答：total 0，accuracy 0.0', () async {
      final LocalPracticeSubmit s = await submitPracticeLocally(
        answers: const <PracticeLocalAnswer>[],
      );
      expect(s.total, 0);
      expect(s.accuracy, 0.0);
    });

    test('toSubmitResult：字段原样结转，sessionId 默认是 local- 前缀', () async {
      final LocalPracticeSubmit s = await submitPracticeLocally(
        answers: <PracticeLocalAnswer>[
          answer(true),
          answer(false),
          answer(null),
        ],
      );
      final PracticeSubmitResult r = s.toSubmitResult();

      expect(r.total, 3);
      expect(r.correct, 1);
      expect(r.wrong, 1);
      expect(r.unjudged, 1);
      expect(r.createdAt, s.createdAt);
      // 结果页据此判断「本地练习」：sessionId 非空但带 local- 前缀。
      expect(r.sessionId, startsWith('local-'));
      expect(r.sessionId.length, greaterThan('local-'.length));
    });

    test('toSubmitResult：显式传 sessionId 时用它（上传成功的路径）', () async {
      final LocalPracticeSubmit s = await submitPracticeLocally(
        answers: <PracticeLocalAnswer>[answer(true)],
      );
      expect(s.toSubmitResult(sessionId: 'srv-session-1').sessionId, 'srv-session-1');
    });

    test('newLocalSessionId 每次不同且都是 local- 前缀', () {
      final String a = newLocalSessionId();
      final String b = newLocalSessionId();
      expect(a, startsWith('local-'));
      expect(b, startsWith('local-'));
      expect(a, isNot(b));
    });

  // ── m59429 批次2：wire id → local_id 解析回归 ─────────────────────────────
  // 同步下来的考试档案 `server_id` 与 `local_id` 不同，页面拿到的 wire id
  // 是 `server_id ?? local_id`，而 `subjects.exam_profile_id` 存的是父档案的
  // local_id、`knowledge_nodes.subject_id` 存的是科目的 local_id。
  // 不解析 → 查 0 行 → 练习配置页「科目为空」并回落云端（慢/超时）。
  group('科目/考点：wire id → local_id 解析', () {
    const String kProfileLocal = 'ep-local';
    const String kProfileWire = 'ep-wire';
    const String kSubjectLocal = 'sub-local';
    const String kSubjectWire = 'sub-wire';
    const String kNodeLocal = 'kn-local';
    const String kNodeWire = 'kn-wire';

    Future<Database> seedHierarchy() async {
      final Database db = await LocalDb.instance.database;
      await db.insert('exam_profiles', <String, Object?>{
        'local_id': kProfileLocal,
        'server_id': kProfileWire,
        'sync_state': 1,
        'user_id': kMe,
        'exam_type': 'custom',
        'target_label': '省考 · 行测',
        'status': 'active',
        'version': 2,
      });
      await db.insert('subjects', <String, Object?>{
        'local_id': kSubjectLocal,
        'server_id': kSubjectWire,
        'sync_state': 1,
        'exam_profile_id': kProfileLocal,
        'name': '判断推理',
        'kind': 'main',
        'version': 1,
      });
      await db.insert('knowledge_nodes', <String, Object?>{
        'local_id': kNodeLocal,
        'server_id': kNodeWire,
        'sync_state': 1,
        'subject_id': kSubjectLocal,
        'title': '充分必要条件',
        'freq_tag': 'high',
        'version': 1,
      });
      return db;
    }

    test('loadPracticeSubjects：传档案 server_id（wire id）能查到科目', () async {
      await seedHierarchy();
      final List<Map<String, Object?>> subjects =
          await loadPracticeSubjects(kProfileWire);
      expect(subjects, hasLength(1));
      expect(subjects.first['id'], kSubjectWire);
      expect(subjects.first['name'], '判断推理');
    });

    test('loadPracticeSubjects：传档案 local_id 同样能查到科目', () async {
      await seedHierarchy();
      final List<Map<String, Object?>> subjects =
          await loadPracticeSubjects(kProfileLocal);
      expect(subjects, hasLength(1));
      expect(subjects.first['name'], '判断推理');
    });

    test('loadPracticeSubjects：不存在的档案 id → 空列表（不抛）', () async {
      await seedHierarchy();
      expect(await loadPracticeSubjects('ep-missing'), isEmpty);
    });

    test('loadKnowledgeNodes：传科目 server_id（wire id）能查到考点', () async {
      await seedHierarchy();
      final List<Map<String, Object?>> nodes = await loadKnowledgeNodes(kSubjectWire);
      expect(nodes, hasLength(1));
      expect(nodes.first['id'], kNodeWire);
      expect(nodes.first['title'], '充分必要条件');
      expect(nodes.first['freq_tag'], 'high');
    });

    test('loadKnowledgeNodes：传科目 local_id 同样能查到考点', () async {
      await seedHierarchy();
      final List<Map<String, Object?>> nodes = await loadKnowledgeNodes(kSubjectLocal);
      expect(nodes, hasLength(1));
      expect(nodes.first['title'], '充分必要条件');
    });

    test('loadFirstSubject：传档案 wire id → 返回第一门科目的 wire id', () async {
      await seedHierarchy();
      final Map<String, Object?>? subject = await loadFirstSubject(kProfileWire);
      expect(subject, isNotNull);
      expect(subject!['id'], kSubjectWire);
      expect(subject['name'], '判断推理');
    });

    test('loadFirstSubject：本地新建档案（server_id 为空）用 local_id 也能查到', () async {
      final Database db = await LocalDb.instance.database;
      await db.insert('exam_profiles', <String, Object?>{
        'local_id': 'ep-local-only',
        'user_id': kMe,
        'target_label': '自定义',
        'status': 'active',
        'version': 1,
      });
      await db.insert('subjects', <String, Object?>{
        'local_id': 'sub-local-only',
        'exam_profile_id': 'ep-local-only',
        'name': '数量关系',
        'version': 1,
      });
      final Map<String, Object?>? subject = await loadFirstSubject('ep-local-only');
      expect(subject, isNotNull);
      expect(subject!['id'], 'sub-local-only');
      expect(subject['name'], '数量关系');
    });
  });  });
}
