// 本地模考「组卷 → 作答 → 本地判分 → 本地报告」的单元测试（任务 D2/D3）。
//
// 为什么用 FFI 而不是 mock 掉 DAO：`createLocalMockExam` / `submitLocalMockExam`
// 的价值有一大半落在 SQL 上 ——
//   · 抽题范围是 `knowledge_node_id`（module）还是 `subject_id`（full）；
//   · 「可用题不足就整体回滚」依赖真事务的 rollback 语义；
//   · 快照是 `mock_exam_questions` 里的独立行，题目被改/删后仍要能答题。
// 把 DAO 换成内存 List 就只剩「函数被调用了」。因此与 `local_db_test.dart` /
// `local_practice_test.dart` 共用同一套搭法：`sqflite_common_ffi` + 每个用例一个
// 临时库文件（[LocalDb] 是全局单例，内存库在 close 后的行为依赖 FFI 实现细节）。
//
// 覆盖范围（对应任务书验收项）：
//   1. v4 建表：三张新表与三个新索引都在（`LocalDb.inspect()`）；
//   2. 组卷：抽到 N 题、快照落库、可按 seq 读回、快照不随题库改动而变；
//   3. 题量不足：抛 `InsufficientQuestionsException` 且一个字都不落库；
//   4. 判分：选择题按**选项集合**比（`BA` == `AB`）、中文填空题按归一文本比
//      （全角/空白/中文标点归一，汉字不能被吃掉）、主观题不判分（is_correct = NULL）；
//   5. 报告：`loadLocalMockReport` 的产出能被 `MockReport.fromJson` 反序列化，
//      `overall` / `module_accuracy` / `avg_duration_ms` 数值正确。

import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:tillroad_app/api/mock_api.dart';
import 'package:tillroad_app/config/local_config.dart';
import 'package:tillroad_app/local/dao/dao_base.dart';
import 'package:tillroad_app/local/dao/question_dao.dart';
import 'package:tillroad_app/local/local_db.dart';
import 'package:tillroad_app/local/local_mock.dart';
import 'package:tillroad_app/local/local_schema.dart';

void main() {
  // sqflite 在 `flutter test` 的宿主环境（Windows）没有平台实现，必须桥到宿主的
  // sqlite3；FFI 初始化只需一次。
  setUpAll(() {
    sqfliteFfiInit();
    LocalDb.debugFactoryOverride = databaseFactoryFfi;
  });

  late Directory tempDir;
  late String dbPath;

  setUp(() async {
    tempDir = await Directory.systemTemp.createTemp('tillroad_local_mock_test_');
    dbPath = p.join(tempDir.path, 'test.db');
    LocalDb.debugPathOverride = dbPath;
    await LocalDb.instance.close();
    // `local_mock.dart` 的所有公开函数在 `kLocalDbReady == false` 时抛
    // `LocalDbUnavailableException`（刻意不静默回落云端）。生产环境由
    // `main._initLocalDb()` 置位；测试里必须自己置真，否则每个用例都只会
    // 验到那条降级分支。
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
  const String kMe = 'user-me';
  const String kProfile = 'profile-1';
  const String kSubject = 'subject-1';
  /// 判分用的考点：4 道题，覆盖「选择题/中文填空/主观题/答错的选择题」。
  const String kNodeGrade = 'node-grade';
  /// 题量用的考点：单独一组，避免被随机抽题搅乱判分用例的期望值。
  const String kNodeMany = 'node-many';

  const List<LocalQuestionOption> kOptions = <LocalQuestionOption>[
    LocalQuestionOption(key: 'A', text: '选项 A'),
    LocalQuestionOption(key: 'B', text: '选项 B'),
    LocalQuestionOption(key: 'C', text: '选项 C'),
    LocalQuestionOption(key: 'D', text: '选项 D'),
  ];

  /// 造一道本地题。只暴露本文件关心的字段，其余走默认值 ——
  /// 抽题 SQL 不看 `batch_id` / `tags`，写死反而掩盖「查询条件漏加」的 bug。
  LocalQuestion makeQuestion({
    required String localId,
    String? nodeId,
    String? subjectId = kSubject,
    String type = 'choice',
    String? answer = 'A',
    bool isSubjective = false,
    List<LocalQuestionOption> options = kOptions,
    String? analysis,
    bool official = false,
    String? serverId,
  }) {
    final String now = nowIso();
    return LocalQuestion(
      localId: localId,
      serverId: serverId,
      userId: kMe,
      subjectId: subjectId,
      knowledgeNodeId: nodeId,
      type: type,
      stem: '题干 $localId',
      options: options,
      answer: answer,
      analysis: analysis,
      isSubjective: isSubjective,
      isOfficial: official,
      // `content_hash` 是 NOT NULL；用 localId 派生保证互不相同（索引非 UNIQUE，
      // 这里只是为了让造出来的行看起来像真的）。
      contentHash: 'hash-$localId',
      createdAt: now,
      updatedAt: now,
    );
  }

  Future<void> insertQuestions(List<LocalQuestion> questions) async {
    final Database db = await LocalDb.instance.database;
    const QuestionDao dao = QuestionDao();
    await dao.insertQuestions(db, questions);
  }

  /// 判分用例的题库（都归 [kNodeGrade]）：
  ///   · g-choice      选择题，标准答案 `AB`（多选题，用来验证「集合比较」）
  ///   · g-fill        填空题，标准答案 `光合作用`（中文，验证标点/空白归一）
  ///   · g-subj        简答题（主观题），不判分
  ///   · g-choice-bad  选择题，标准答案 `C`（用户答 A → 错，用来验证分母）
  Future<void> seedGradeBank() async {
    await insertQuestions(<LocalQuestion>[
      makeQuestion(
        localId: 'g-choice',
        nodeId: kNodeGrade,
        type: 'choice',
        answer: 'AB',
        analysis: '解析 g-choice',
      ),
      makeQuestion(
        localId: 'g-fill',
        nodeId: kNodeGrade,
        type: 'fill',
        options: const <LocalQuestionOption>[],
        answer: '光合作用',
      ),
      makeQuestion(
        localId: 'g-subj',
        nodeId: kNodeGrade,
        type: 'short_answer',
        options: const <LocalQuestionOption>[],
        answer: '答对即可',
        isSubjective: true,
      ),
      makeQuestion(
        localId: 'g-choice-bad',
        nodeId: kNodeGrade,
        type: 'choice',
        answer: 'C',
      ),
    ]);
  }

  Future<int> countRows(String table) async {
    final Database db = await LocalDb.instance.database;
    final List<Map<String, Object?>> rows =
        await db.rawQuery('SELECT COUNT(*) AS n FROM $table');
    return (rows.first['n'] as int?) ?? 0;
  }

  // ── 1. v4 建表 ────────────────────────────────────────────────────────────
  group('v4 建表', () {
    test('三张本地模考表与三个索引都建出来了', () async {
      final LocalDbInventory inv = await LocalDb.instance.inspect();

      expect(inv.missingTables, isEmpty, reason: '缺少表：${inv.missingTables}');
      expect(inv.missingIndexes, isEmpty, reason: '缺少索引：${inv.missingIndexes}');

      expect(inv.tables, containsAll(<String>[
        'mock_exam_local',
        'mock_exam_questions',
        'mock_reports',
      ]));
      expect(inv.indexes, containsAll(<String>[
        'idx_local_me_profile',
        'idx_local_meq_exam',
        'idx_local_meq_q',
      ]));

      // 清单本身也必须是 v4 的：`kLocalTableNames` / `kLocalIndexNames` 漏写
      // 会让「声明与实建」悄悄漂移（inspect 的 missing* 也就查不出来）。
      // v5 第二轮：缺陷单题面快照五列新增，schema 版本随之升到 5。
      expect(kLocalSchemaVersion, 7);
      expect(kLocalTableNames, contains('mock_exam_local'));
      expect(kLocalIndexNames, contains('idx_local_meq_q'));
    });

    test('mock_exam_questions 的 is_correct 可空、seq 非空', () async {
      final Database db = await LocalDb.instance.database;
      final List<Map<String, Object?>> cols =
          await db.rawQuery('PRAGMA table_info(mock_exam_questions)');
      final Map<String, Map<String, Object?>> byName =
          <String, Map<String, Object?>>{
        for (final Map<String, Object?> c in cols) c['name']! as String: c,
      };

      expect(byName.keys, containsAll(<String>[
        'local_id',
        'mock_exam_local_id',
        'seq',
        'question_local_id',
        'question_server_id',
        'stem',
        'type',
        'options',
        'answer',
        'analysis',
        'is_subjective',
        'user_answer',
        'is_correct',
        'duration_ms',
        'self_judged',
      ]));
      // 「未判分」必须能用 NULL 表达（主观题/无标准答案的题不进正确率分母）。
      expect(byName['is_correct']!['notnull'], 0);
      expect(byName['seq']!['notnull'], 1);
    });
  });

  // ── 2. 组卷 ───────────────────────────────────────────────────────────────
  group('createLocalMockExam', () {
    test('module 模式按考点抽 N 题并写入快照', () async {
      await seedGradeBank();

      final LocalMockExam exam = await createLocalMockExam(
        examProfileId: kProfile,
        mode: 'module',
        knowledgeNodeId: kNodeGrade,
        // 抽 4 题 = 题库恰好 4 题：`ORDER BY RANDOM()` 抽样不确定，
        // 若只要 3 题就无法保证某一题（如 g-choice）必被抽中，断言会 flake。
        questionCount: 4,
        durationLimitMs: 600000,
        userId: kMe,
      );

      expect(exam.localId, isNotEmpty);
      expect(exam.mode, 'module');
      expect(exam.knowledgeNodeId, kNodeGrade);
      expect(exam.durationLimitMs, 600000);
      expect(exam.status, LocalMockStatus.created);
      expect(exam.isSubmitted, isFalse);
      // 本地卷没有云端身份：server_id 恒 NULL，等 D4 推送成功再回填。
      expect(exam.serverId, isNull);

      final List<LocalMockQuestion> qs =
          await listLocalMockQuestions(exam.localId);
      expect(qs.length, 4);
      // seq 从 0 起、连续，决定答题顺序。
      expect(qs.map((LocalMockQuestion q) => q.seq).toList(), <int>[0, 1, 2, 3]);

      // 抽到的题必须都来自该考点。
      final Set<String> pickedIds = qs
          .map((LocalMockQuestion q) => q.questionLocalId!)
          .toSet();
      expect(
        pickedIds.difference(<String>{
          'g-choice',
          'g-fill',
          'g-subj',
          'g-choice-bad',
        }),
        isEmpty,
      );

      // 快照内容完整：题干/题型/答案/解析都落了库（报告页与「历史卷复现」
      // 都靠它们，不允许回查题库）。
      for (final LocalMockQuestion q in qs) {
        expect(q.stem, isNotEmpty);
        expect(q.type, isNotEmpty);
        expect(q.answer, isNotNull);
      }
      final LocalMockQuestion choice =
          qs.firstWhere((LocalMockQuestion q) => q.questionLocalId == 'g-choice');
      expect(choice.options.length, 4);
      expect(choice.options.first.key, 'A');
      expect(choice.analysis, '解析 g-choice');
      expect(choice.isCorrect, isNull, reason: '未交卷时不该有判分结果');
    });

    test('full 模式按科目抽题（不看考点）', () async {
      // 3 道在该科目下、1 道在别的科目下：full 模式只应抽到前 3 道。
      await insertQuestions(<LocalQuestion>[
        makeQuestion(localId: 's-a', nodeId: 'n1'),
        makeQuestion(localId: 's-b', nodeId: 'n2'),
        makeQuestion(localId: 's-c', nodeId: kNodeGrade),
        makeQuestion(
          localId: 's-other',
          subjectId: 'subject-other',
          nodeId: 'n3',
        ),
      ]);

      final LocalMockExam exam = await createLocalMockExam(
        examProfileId: kProfile,
        mode: 'full',
        subjectId: kSubject,
        questionCount: 3,
        userId: kMe,
      );

      final List<LocalMockQuestion> qs =
          await listLocalMockQuestions(exam.localId);
      expect(qs.length, 3);
      final Set<String> picked =
          qs.map((LocalMockQuestion q) => q.questionLocalId!).toSet();
      expect(picked, containsAll(<String>['s-a', 's-b', 's-c']));
      expect(picked, isNot(contains('s-other')));
    });

    test('快照不随题库改动而变（组卷后再改题/删题）', () async {
      await seedGradeBank();
      final LocalMockExam exam = await createLocalMockExam(
        examProfileId: kProfile,
        mode: 'module',
        knowledgeNodeId: kNodeGrade,
        questionCount: 4,
        userId: kMe,
      );

      // 组卷之后把题库里的「标准答案」改掉 —— 快照必须还是旧答案，
      // 否则同一张卷在改题前后会得到不同的成绩。
      final Database db = await LocalDb.instance.database;
      await db.update(
        'questions',
        <String, Object?>{'answer': 'A'},
        where: 'local_id = ?',
        whereArgs: <Object?>['g-choice'],
      );

      final List<LocalMockQuestion> qs =
          await listLocalMockQuestions(exam.localId);
      final LocalMockQuestion snap =
          qs.firstWhere((LocalMockQuestion q) => q.questionLocalId == 'g-choice');
      expect(snap.answer, 'AB');
      expect(snap.analysis, '解析 g-choice');
    });

    test('可用题不足：抛 InsufficientQuestionsException 且不落半张卷', () async {
      await insertQuestions(<LocalQuestion>[
        makeQuestion(localId: 'm1', nodeId: kNodeMany),
        makeQuestion(localId: 'm2', nodeId: kNodeMany),
      ]);

      Object? caught;
      try {
        await createLocalMockExam(
          examProfileId: kProfile,
          mode: 'module',
          knowledgeNodeId: kNodeMany,
          questionCount: 5,
          userId: kMe,
        );
      } catch (e) {
        caught = e;
      }

      expect(caught, isA<InsufficientQuestionsException>());
      final InsufficientQuestionsException e =
          caught! as InsufficientQuestionsException;
      expect(e.available, 2);
      expect(e.requested, 5);
      // 文案给页面用（「题库中该范围仅剩 2 题…」），不是空串。
      expect(e.message(), contains('2'));
      expect(e.message(), contains('5'));

      // 关键：不能留下半张卷 —— 卷与题目快照都必须是 0 行。
      expect(await countRows('mock_exam_local'), 0);
      expect(await countRows('mock_exam_questions'), 0);
      expect(await countRows('mock_reports'), 0);
    });

    test('参数校验：未知模式 / 缺考点 / 缺科目 / 题量为 0', () async {
      await expectLater(
        createLocalMockExam(
          examProfileId: kProfile,
          mode: 'quick',
          questionCount: 1,
          userId: kMe,
        ),
        throwsA(isA<LocalMockExamException>()),
      );
      await expectLater(
        createLocalMockExam(
          examProfileId: kProfile,
          mode: 'module',
          questionCount: 1,
          userId: kMe,
        ),
        throwsA(isA<LocalMockExamException>()),
      );
      await expectLater(
        createLocalMockExam(
          examProfileId: kProfile,
          mode: 'full',
          questionCount: 1,
          userId: kMe,
        ),
        throwsA(isA<LocalMockExamException>()),
      );
      await expectLater(
        createLocalMockExam(
          examProfileId: kProfile,
          mode: 'module',
          knowledgeNodeId: kNodeGrade,
          questionCount: 0,
          userId: kMe,
        ),
        throwsA(isA<LocalMockExamException>()),
      );
      expect(await countRows('mock_exam_local'), 0);
    });
  });

  // ── 3. 作答暂存 ───────────────────────────────────────────────────────────
  group('saveLocalMockAnswer', () {
    test('按题库 id 或快照行 id 都能写进同一行', () async {
      await seedGradeBank();
      final LocalMockExam exam = await createLocalMockExam(
        examProfileId: kProfile,
        mode: 'module',
        knowledgeNodeId: kNodeGrade,
        questionCount: 1,
        userId: kMe,
      );
      final LocalMockQuestion q =
          (await listLocalMockQuestions(exam.localId)).single;

      // 用题库 id 写
      await saveLocalMockAnswer(
        exam.localId,
        questionId: q.questionLocalId!,
        answerText: 'B',
        durationMs: 1234,
      );
      // 用快照行 id 覆盖同一行
      await saveLocalMockAnswer(
        exam.localId,
        questionId: q.localId,
        answerText: 'C',
        durationMs: 4321,
      );

      final LocalMockQuestion after =
          (await listLocalMockQuestions(exam.localId)).single;
      expect(after.userAnswer, 'C');
      expect(after.durationMs, 4321);
      // 暂存不判分：交卷时才统一算成绩。
      expect(after.isCorrect, isNull);

      await expectLater(
        saveLocalMockAnswer(
          exam.localId,
          questionId: 'no-such-question',
          answerText: 'A',
        ),
        throwsA(isA<LocalMockExamException>()),
      );
    });
  });

  // ── 4. 交卷 + 本地判分 ────────────────────────────────────────────────────
  group('submitLocalMockExam 判分', () {
    /// 组一张「4 道判分题全在同一考点」的卷（题量=题库量，抽题必然全中）。
    Future<LocalMockExam> createGradeExam() async {
      await seedGradeBank();
      return createLocalMockExam(
        examProfileId: kProfile,
        mode: 'module',
        knowledgeNodeId: kNodeGrade,
        questionCount: 4,
        userId: kMe,
      );
    }

    Future<LocalMockExam> submitAll(LocalMockExam exam) {
      return submitLocalMockExam(
        exam.localId,
        answers: <String, String>{
          // 选择题：标准答案 `AB`，作答 `BA` —— 顺序不同但选项集合相同。
          'g-choice': 'BA',
          // 填空题：标准答案 `光合作用`，作答带空格与中文句号。
          'g-fill': ' 光合 作用。',
          // 主观题：答什么都行，不判分。
          'g-subj': '我写了一段自己的理解',
          // 选择题：标准答案 `C`，作答 `A` —— 错。
          'g-choice-bad': 'A',
        },
        durationsMs: <String, int>{
          'g-choice': 1000,
          'g-fill': 2000,
          'g-subj': 3000,
          'g-choice-bad': 4000,
        },
      );
    }

    test('选择题按选项集合比、中文填空题按归一文本比、主观题不判分', () async {
      final LocalMockExam exam = await createGradeExam();
      final LocalMockExam submitted = await submitAll(exam);

      expect(submitted.status, LocalMockStatus.submitted);
      expect(submitted.isSubmitted, isTrue);
      expect(submitted.submittedAt, isNotNull);
      expect(submitted.version, exam.version + 1);

      final List<LocalMockQuestion> qs =
          await listLocalMockQuestions(exam.localId);
      final Map<String, LocalMockQuestion> byQid =
          <String, LocalMockQuestion>{
        for (final LocalMockQuestion q in qs) q.questionLocalId!: q,
      };

      // ① 选择题：`BA` 与 `AB` 视为同一集合 → 对。
      //    这条同时是「optionCount 必须传进判分」的回归测试：漏传会走文本
      //    逐字比较，`BA` != `AB` 被判错。
      expect(byQid['g-choice']!.isCorrect, isTrue);
      expect(byQid['g-choice']!.userAnswer, 'BA');
      expect(byQid['g-choice']!.durationMs, 1000);

      // ② 中文填空题：全角折半角 + 去空白 + 去中文标点后逐字比 → 对。
      //    汉字不能被吃掉（用 `[^A-Za-z]` 归一的话两边都会变空串而误判为对，
      //    这里用一个「错的」并列用例来排除那种假阳性，见下面 ④）。
      expect(byQid['g-fill']!.isCorrect, isTrue);

      // ③ 主观题：不判分，is_correct 落 NULL（三态），不进正确率分母。
      expect(byQid['g-subj']!.isCorrect, isNull);
      expect(byQid['g-subj']!.userAnswer, '我写了一段自己的理解');

      // ④ 答错的选择题 → 明确 false（不是 null）。
      expect(byQid['g-choice-bad']!.isCorrect, isFalse);
    });

    test('中文填空题的回答答错必须判错（汉字没被吃掉）', () async {
      // 与「归一后误判为对」互斥的对照用例：如果归一化把汉字全部删掉，
      // 标准答案与「完全不同的中文」都会变成空串，`gradeMockAnswer`
      // 会因 expected 为空而返回 null，这里断言的是 true/false 而非 null。
      expect(
        gradeMockAnswer(
          type: 'fill',
          isSubjective: false,
          standardAnswer: '光合作用',
          userAnswer: '呼吸作用',
          optionCount: 0,
        ),
        isFalse,
      );
      expect(
        gradeMockAnswer(
          type: 'fill',
          isSubjective: false,
          standardAnswer: '光合作用',
          userAnswer: ' 光合作用 ',
          optionCount: 0,
        ),
        isTrue,
      );
      // 全角字母也要折成半角（`ＡＢ` → `AB`）。
      expect(
        gradeMockAnswer(
          type: 'fill',
          isSubjective: false,
          standardAnswer: 'AB',
          userAnswer: 'ＡＢ',
          optionCount: 0,
        ),
        isTrue,
      );
    });

    test('重复交卷抛异常；未作答的题记为错而不是未判分', () async {
      final LocalMockExam exam = await createGradeExam();

      // 只答一题，其余留空：有标准答案但没作答 = 错（与后端
      // `gradeAnswer` 的 `actual === '' → false` 同口径）。
      await submitLocalMockExam(
        exam.localId,
        answers: <String, String>{'g-choice': 'AB'},
        durationsMs: <String, int>{},
      );
      final List<LocalMockQuestion> qs =
          await listLocalMockQuestions(exam.localId);
      final Map<String, LocalMockQuestion> byQid =
          <String, LocalMockQuestion>{
        for (final LocalMockQuestion q in qs) q.questionLocalId!: q,
      };
      expect(byQid['g-choice']!.isCorrect, isTrue);
      expect(byQid['g-fill']!.isCorrect, isFalse);
      expect(byQid['g-choice-bad']!.isCorrect, isFalse);
      expect(byQid['g-subj']!.isCorrect, isNull);

      await expectLater(
        submitLocalMockExam(exam.localId, answers: const <String, String>{},
            durationsMs: const <String, int>{}),
        throwsA(isA<LocalMockExamException>()),
      );
      await expectLater(
        submitLocalMockExam('no-such-exam', answers: const <String, String>{},
            durationsMs: const <String, int>{}),
        throwsA(isA<LocalMockExamException>()),
      );
    });
  });

  // ── 5. 本地报告 ───────────────────────────────────────────────────────────
  group('本地报告', () {
    Future<LocalMockExam> submittedExam() async {
      await seedGradeBank();
      final LocalMockExam exam = await createLocalMockExam(
        examProfileId: kProfile,
        mode: 'module',
        knowledgeNodeId: kNodeGrade,
        questionCount: 4,
        userId: kMe,
      );
      return submitLocalMockExam(
        exam.localId,
        answers: <String, String>{
          'g-choice': 'BA',
          'g-fill': ' 光合 作用。',
          'g-subj': '主观题作答',
          'g-choice-bad': 'A',
        },
        durationsMs: <String, int>{
          'g-choice': 1000,
          'g-fill': 2000,
          'g-subj': 3000,
          'g-choice-bad': 4000,
        },
      );
    }

    test('报告落库，且能被 MockReport.fromJson 反序列化', () async {
      final LocalMockExam exam = await submittedExam();

      // 走「原始 JSON → fromJson」这条线：报告页/列表页拿到的就是这份 JSON，
      // 只有它能反序列化，报告页才可能零改动渲染本地卷。
      final Map<String, Object?>? raw = await readLocalMockReportJson(exam.localId);
      expect(raw, isNotNull);
      final MockReport report = MockReport.fromJson(raw!);

      // 落库的是 TEXT（JSON 字符串），不是 sqflite 的 blob。
      final Database db = await LocalDb.instance.database;
      final List<Map<String, Object?>> rows = await db.query(
        'mock_reports',
        where: 'mock_exam_local_id = ?',
        whereArgs: <Object?>[exam.localId],
      );
      expect(rows.length, 1);
      expect(rows.first['report'], isA<String>());
      expect(
        (jsonDecode(rows.first['report']! as String) as Map<String, Object?>).keys,
        containsAll(<String>[
          'module_accuracy',
          'avg_duration_ms',
          'stability',
          'defect_repeat_rate',
          'strategy_execution',
          'v3_candidates',
          'overall',
          'ungraded_count',
        ]),
      );

      // overall：分母只计已判分（选择题 ×2 + 填空题 ×1），主观题进 ungraded。
      expect(report.overall.correct, 2);
      expect(report.overall.total, 3);
      expect(report.overall.ungraded, 1);
      expect(report.ungradedCount, 1);
      expect(report.overall.accuracy, isNotNull);
      expect(report.overall.accuracy!, closeTo(2 / 3, 1e-6));
      expect(report.overall.accuracyPercent, '67%');

      // 时长：4 题都有 duration_ms → 平均 (1000+2000+3000+4000)/4 = 2500。
      expect(report.overallDurationMs, 2500);
    });

    test('module_accuracy 按题型分组，正确率与 ungraded 正确', () async {
      final LocalMockExam exam = await submittedExam();
      final MockReport report = await loadLocalMockReport(exam.localId);

      final Map<String, MockModuleAccuracy> byKey =
          <String, MockModuleAccuracy>{
        for (final MockModuleAccuracy m in report.moduleAccuracy) m.key: m,
      };

      // 本地快照没有 knowledge_node_id 列，分组退化为按题型（详见
      // `local_mock.dart` 的 `_buildReportJson` 说明）。
      expect(byKey.keys, containsAll(<String>['choice', 'fill', 'short_answer']));

      // 选择题：2 题，对 1（g-choice），错 1（g-choice-bad）。
      expect(byKey['choice']!.total, 2);
      expect(byKey['choice']!.correct, 1);
      expect(byKey['choice']!.accuracy!, closeTo(0.5, 1e-6));
      expect(byKey['choice']!.ungraded, 0);

      // 填空题：1 题全对。
      expect(byKey['fill']!.total, 1);
      expect(byKey['fill']!.correct, 1);
      expect(byKey['fill']!.accuracy!, closeTo(1.0, 1e-6));

      // 主观题：0 题已判分，1 题 ungraded → accuracy 为 null（分母为 0）。
      expect(byKey['short_answer']!.total, 0);
      expect(byKey['short_answer']!.ungraded, 1);
      expect(byKey['short_answer']!.accuracy, isNull);

      // 分组标题是中文题型名（不能退化成「考点 xxxxxxxx」）。
      expect(byKey['choice']!.title, '单选题');
      expect(byKey['choice']!.displayTitle, '单选题');

      // duration_by_node 与分组同键，平均时长按题计。
      final Map<String, MockDurationNode> byDur =
          <String, MockDurationNode>{
        for (final MockDurationNode d in report.durationByNode) d.key: d,
      };
      expect(byDur['choice']!.count, 2);
      expect(byDur['choice']!.avgDurationMs, 2500); // (1000 + 4000) / 2
      expect(byDur['short_answer']!.avgDurationMs, 3000);
    });

    test('本地无缺陷单关联：defect_repeat_rate 为 0、v3_candidates 为空', () async {
      final LocalMockExam exam = await submittedExam();
      final MockReport report = await loadLocalMockReport(exam.localId);

      // 口径上正确、数据上为空（不伪造）：本地卷的题没有稳定的云端 id，
      // 无法与缺陷单的 question_id 对上，所以两项都是空。见 local_mock.dart。
      expect(report.defectRepeatRate.repeatCount, 0);
      expect(report.defectRepeatRate.rate, 0);
      expect(report.defectRepeatRate.totalWrong, 1); // 错题数仍然照实统计
      expect(report.v3Candidates, isEmpty);
      // 后端同样恒 null（前端据此不渲染该卡片）。
      expect(report.strategyExecution, isNull);

      // 首次模考：没有历史样本 → stability 为 null。
      expect(report.stability, isNull);
    });

    test('第二次同模式模考后 stability 有值（变异系数）', () async {
      final LocalMockExam first = await submittedExam();

      // 第二张卷：全对（4 题里 3 题判分全对）。
      final LocalMockExam second = await createLocalMockExam(
        examProfileId: kProfile,
        mode: 'module',
        knowledgeNodeId: kNodeGrade,
        questionCount: 4,
        userId: kMe,
      );
      await submitLocalMockExam(
        second.localId,
        answers: <String, String>{
          'g-choice': 'AB',
          'g-fill': '光合作用',
          'g-subj': '再来一次',
          'g-choice-bad': 'C',
        },
        durationsMs: <String, int>{},
      );

      // 第一张卷的报告是交卷时写下的，不会被后来的卷改写。
      final MockReport firstReport = await loadLocalMockReport(first.localId);
      expect(firstReport.overall.accuracy!, closeTo(2 / 3, 1e-6));

      // 第三张卷（全对）算出 stability：此时有 2 个样本（2/3 与 1.0）。
      final LocalMockExam third = await createLocalMockExam(
        examProfileId: kProfile,
        mode: 'module',
        knowledgeNodeId: kNodeGrade,
        questionCount: 4,
        userId: kMe,
      );
      await submitLocalMockExam(
        third.localId,
        answers: <String, String>{
          'g-choice': 'AB',
          'g-fill': '光合作用',
          'g-subj': '第三次',
          'g-choice-bad': 'C',
        },
        durationsMs: <String, int>{},
      );
      final MockReport thirdReport = await loadLocalMockReport(third.localId);
      expect(thirdReport.stability, isNotNull);
      // 两个样本都是 1.0 时 cv = 0；(2/3, 1, 1) 时 cv > 0。这里只断言
      // 「有值且非负」，具体数值依赖历史窗口顺序，不适合写死。
      expect(thirdReport.stability!, greaterThanOrEqualTo(0));
    });

    test('buildLocalMockReport 可重算并覆盖同一行报告', () async {
      final LocalMockExam exam = await submittedExam();
      final MockReport before = await loadLocalMockReport(exam.localId);
      final MockReport rebuilt = await buildLocalMockReport(exam.localId);

      expect(rebuilt.overall.correct, before.overall.correct);
      expect(rebuilt.overall.total, before.overall.total);
      // `mock_exam_local_id` 是主键 + INSERT OR REPLACE → 不会留下两行。
      expect(await countRows('mock_reports'), 1);
    });

    test('未交卷读报告：抛异常（列表页据此区分「还没报告」）', () async {
      await seedGradeBank();
      final LocalMockExam exam = await createLocalMockExam(
        examProfileId: kProfile,
        mode: 'module',
        knowledgeNodeId: kNodeGrade,
        questionCount: 2,
        userId: kMe,
      );

      expect(await readLocalMockReportJson(exam.localId), isNull);
      await expectLater(
        loadLocalMockReport(exam.localId),
        throwsA(isA<LocalMockExamException>()),
      );
      expect(await countRows('mock_reports'), 0);
    });
  });

  // ── 6. 列表 + 云端模型映射 ────────────────────────────────────────────────
  group('listLocalMockExams / asApi', () {
    test('按 examProfileId 过滤、新卷在前、已交卷带 report', () async {
      await seedGradeBank();
      final LocalMockExam created = await createLocalMockExam(
        examProfileId: kProfile,
        mode: 'module',
        knowledgeNodeId: kNodeGrade,
        questionCount: 2,
        userId: kMe,
      );
      final LocalMockExam otherProfile = await createLocalMockExam(
        examProfileId: 'profile-2',
        mode: 'module',
        knowledgeNodeId: kNodeGrade,
        questionCount: 2,
        userId: kMe,
      );

      final List<LocalMockExam> only1 =
          await listLocalMockExams(examProfileId: kProfile);
      expect(only1.length, 1);
      expect(only1.single.localId, created.localId);

      expect((await listLocalMockExams()).length, 2);
      expect(otherProfile.examProfileId, 'profile-2');

      final List<MockExam> asApi =
          await listLocalMockExamsAsApi(examProfileId: kProfile);
      final MockExam item = asApi.single;
      expect(item.id, created.localId); // 本地卷的「id」就是 local_id
      expect(item.examProfileId, kProfile);
      expect(item.mode, 'module');
      expect(item.entries.length, 2);
      expect(item.submittedAt, isNull);
      expect(item.report, isNull, reason: '未交卷不该有报告');
      expect(item.durationLimitMs, isNull);
    });

    test('交卷后 asApi 带上 report（列表卡片直接用正确率）', () async {
      await seedGradeBank();
      final LocalMockExam exam = await createLocalMockExam(
        examProfileId: kProfile,
        mode: 'module',
        knowledgeNodeId: kNodeGrade,
        questionCount: 4,
        userId: kMe,
      );
      await submitLocalMockExam(
        exam.localId,
        answers: <String, String>{
          'g-choice': 'AB',
          'g-fill': '光合作用',
          'g-subj': 'x',
          'g-choice-bad': 'C',
        },
        durationsMs: <String, int>{},
      );

      final MockExam item = (await listLocalMockExamsAsApi()).single;
      expect(item.submittedAt, isNotNull);
      expect(item.report, isNotNull);
      expect(item.entries.where((MockExamEntry e) => e.isCorrect == true).length, 3);

      // 卡片用的 `MockExam` 上的 report 字段就能直接喂 `MockReport.fromJson`。
      final MockReport report = MockReport.fromJson(item.report!);
      expect(report.overall.total, 3);
      expect(report.overall.correct, 3);
    });
  });

  // ── 7. 降级 ───────────────────────────────────────────────────────────────
  group('本地库不可用', () {
    test('所有入口抛 LocalDbUnavailableException，不静默回落云端', () async {
      kLocalDbReady = false;
      expect(
        () => listLocalMockExams(),
        throwsA(isA<LocalDbUnavailableException>()),
      );
      expect(
        () => createLocalMockExam(
          examProfileId: kProfile,
          mode: 'module',
          knowledgeNodeId: kNodeGrade,
          questionCount: 1,
          userId: kMe,
        ),
        throwsA(isA<LocalDbUnavailableException>()),
      );
      expect(
        () => loadLocalMockReport('x'),
        throwsA(isA<LocalDbUnavailableException>()),
      );
      // 唯一的例外：列表页/报告页靠它区分「本地没报告」，所以它返回 null
      // 而不是抛（见函数注释）。
      expect(await readLocalMockReportJson('x'), isNull);
    });
  });

  // ── 8. 归一化函数 ─────────────────────────────────────────────────────────
  group('normalizeMockAnswerText', () {
    test('全角折半角 / 去空白 / 去中英文标点 / 大写，但保留汉字', () {
      expect(normalizeMockAnswerText('  光合 作用。 '), '光合作用');
      expect(normalizeMockAnswerText('光合作用，'), '光合作用');
      expect(normalizeMockAnswerText('a b'), 'AB');
      expect(normalizeMockAnswerText('ＡＢ'), 'AB');
      expect(normalizeMockAnswerText('（一）、二'), '一二');
      expect(normalizeMockAnswerText('hello, world!'), 'HELLOWORLD');
      expect(normalizeMockAnswerText(null), '');
      // 汉字必须原样留下（用 `[^A-Za-z]` 归一会被吃成空串）。
      expect(normalizeMockAnswerText('光合作用'), '光合作用');
      expect(normalizeMockAnswerText('光合作用'), isNot(''));
    });

    test('isMockAutoGradable：主观题与简答/论述不自动判分', () {
      expect(isMockAutoGradable(type: 'choice', isSubjective: false), isTrue);
      expect(isMockAutoGradable(type: 'fill', isSubjective: false), isTrue);
      expect(isMockAutoGradable(type: 'short_answer', isSubjective: false), isFalse);
      expect(isMockAutoGradable(type: 'essay', isSubjective: false), isFalse);
      expect(isMockAutoGradable(type: 'choice', isSubjective: true), isFalse);
    });

    test('没有选项的题退回文本比（脏数据 `type=choice` 但选项为空）', () {
      expect(
        gradeMockAnswer(
          type: 'choice',
          isSubjective: false,
          standardAnswer: 'A',
          userAnswer: 'A',
          optionCount: 0,
        ),
        isTrue,
      );
      // 题库没标准答案 → 无法判分（null），不能算用户答错。
      expect(
        gradeMockAnswer(
          type: 'choice',
          isSubjective: false,
          standardAnswer: null,
          userAnswer: 'A',
          optionCount: 4,
        ),
        isNull,
      );
    });
  });
}
