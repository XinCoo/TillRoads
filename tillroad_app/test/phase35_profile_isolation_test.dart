// 阶段3.5：多考试目标上下文隔离回归（FFI 真 SQLite）。
//
// 覆盖三个 bug 的数据层：
//   1. 不选科目时 pickPracticeQuestions 能抽全库（Bug1 的 DAO 前提）；
//   2. loadPracticeSubjects 严格按 exam_profile_id 过滤，目标 B 无科目时为空（Bug2）；
//   3. loadExamProfileStats 的三项统计随 exam_profile 变化，不串用别的目标（Bug3）。
// 另测全局 currentExamProfileId 的 set/get（主页切卡 → 练习页传参的载体）。

import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:tillroad_app/config/api_config.dart';
import 'package:tillroad_app/local/dao/dao_base.dart';
import 'package:tillroad_app/local/dao/question_dao.dart';
import 'package:tillroad_app/local/local_db.dart';
import 'package:tillroad_app/local/local_practice.dart';
import 'package:tillroad_app/local/local_queries.dart';

void main() {
  setUpAll(() {
    sqfliteFfiInit();
    LocalDb.debugFactoryOverride = databaseFactoryFfi;
  });

  late Directory tempDir;
  late String dbPath;

  setUp(() async {
    tempDir = await Directory.systemTemp.createTemp('tillroad_p35_test_');
    dbPath = p.join(tempDir.path, 'test.db');
    LocalDb.debugPathOverride = dbPath;
    await LocalDb.instance.close();
  });

  tearDown(() async {
    await LocalDb.instance.close();
    LocalDb.debugPathOverride = null;
    if (tempDir.existsSync()) tempDir.deleteSync(recursive: true);
    setCurrentExamProfileId('');
  });

  const String kMe = 'user-me';
  const String kProfileA = 'profile-A';
  const String kProfileB = 'profile-B';
  const String kSubA = 'sub-A';
  const String kSubB = 'sub-B';

  Future<Database> openDb() => LocalDb.instance.database;

  Future<void> insertProfile(String localId) async {
    final Database d = await openDb();
    await d.insert('exam_profiles', <String, Object?>{
      'local_id': localId,
      'user_id': kMe,
      'status': 'active',
      'target_label': localId,
      'created_at': nowIso(),
      'updated_at': nowIso(),
    });
  }

  Future<void> insertSubject(String localId, String profileId) async {
    final Database d = await openDb();
    await d.insert('subjects', <String, Object?>{
      'local_id': localId,
      'exam_profile_id': profileId,
      'name': localId,
      'created_at': nowIso(),
      'updated_at': nowIso(),
    });
  }

  LocalQuestion question(String id, String subjectId) => LocalQuestion(
    localId: id,
    serverId: null,
    userId: kMe,
    subjectId: subjectId,
    stem: '题 $id',
    type: 'single',
    options: const <LocalQuestionOption>[],
    answer: 'A',
    contentHash: 'hash-$id',
    createdAt: nowIso(),
    updatedAt: nowIso(),
  );

  Future<void> insertAttempt(String questionId, String sessionId) async {
    final Database d = await openDb();
    await d.insert('practice_sessions', <String, Object?>{
      'local_id': sessionId,
      'user_id': kMe,
      'subject_id': kSubA,
      'total': 1,
      'created_at': nowIso(),
      'updated_at': nowIso(),
    });
    await d.insert('attempts', <String, Object?>{
      'local_id': 'att-$questionId',
      'question_id': questionId,
      'user_id': kMe,
      'session_id': sessionId,
      'is_correct': 1,
      'created_at': nowIso(),
      'updated_at': nowIso(),
    });
  }

  Future<void> insertDefect(String profileId) async {
    final Database d = await openDb();
    await d.insert('defect_tickets', <String, Object?>{
      'local_id': 'dt-$profileId',
      'user_id': kMe,
      'exam_profile_id': profileId,
      'status': 'DRAFT',
      'created_at': nowIso(),
      'updated_at': nowIso(),
    });
  }

  group('Bug1：不选科目抽全库', () {
    test('subjectId 为空时抽到跨科目全部题，不受单科限制', () async {
      await insertProfile(kProfileA);
      await insertSubject(kSubA, kProfileA);
      await insertSubject(kSubB, kProfileA);
      await const QuestionDao().insertQuestions(await openDb(), <LocalQuestion>[
        question('q-a1', kSubA),
        question('q-b1', kSubB),
      ]);

      final LocalPracticePick pick = await pickPracticeQuestions(
        userId: kMe,
        subjectId: null,
        count: 10,
        source: LocalQuestionSource.all,
      );
      expect(pick.available, 2, reason: '不选科目应抽到两个科目共 2 题');
      expect(
        pick.items.map((LocalPracticeQuestion q) => q.localId).toSet(),
        <String>{'q-a1', 'q-b1'},
      );
    });
  });

  group('Bug2：目标科目隔离', () {
    test('loadPracticeSubjects 按 exam_profile_id 过滤：A 有科目、B 为空', () async {
      await insertProfile(kProfileA);
      await insertProfile(kProfileB);
      await insertSubject(kSubA, kProfileA); // 只给 A 建科目

      final List<Map<String, Object?>> a = await loadPracticeSubjects(
        kProfileA,
      );
      final List<Map<String, Object?>> b = await loadPracticeSubjects(
        kProfileB,
      );
      expect(a.length, 1, reason: '目标 A 应有 1 门科目');
      expect(b, isEmpty, reason: '目标 B 没有科目，绝不能串用 A 的科目');
    });

    test('全局 currentExamProfileId set/get，切空与重设', () async {
      expect(kCurrentExamProfileId, '');
      setCurrentExamProfileId('  $kProfileB  ');
      expect(kCurrentExamProfileId, kProfileB, reason: '两端空格应被裁掉');
      setCurrentExamProfileId(kProfileA);
      expect(kCurrentExamProfileId, kProfileA);
      setCurrentExamProfileId('');
      expect(kCurrentExamProfileId, '');
    });
  });

  group('Bug3：卡片统计按目标隔离', () {
    test('题库/已练/缺陷三项随 exam_profile 变化，切卡后不串数', () async {
      await insertProfile(kProfileA);
      await insertProfile(kProfileB);
      await insertSubject(kSubA, kProfileA);
      await insertSubject(kSubB, kProfileB);
      await const QuestionDao().insertQuestions(await openDb(), <LocalQuestion>[
        question('q-a1', kSubA),
        question('q-a2', kSubA),
        question('q-b1', kSubB),
      ]);
      await insertAttempt('q-a1', 'sess-a1'); // A 目标练过 1 题
      await insertDefect(kProfileA); // A 目标 1 张缺陷单

      final Map<String, int> statsA = await loadExamProfileStats(
        kProfileA,
        userId: kMe,
      );
      final Map<String, int> statsB = await loadExamProfileStats(
        kProfileB,
        userId: kMe,
      );

      expect(statsA['question_total'], 2);
      expect(statsA['practiced_total'], 1);
      expect(statsA['defect_total'], 1);
      expect(statsB['question_total'], 1, reason: 'B 目标只有 sub-B 下 1 题');
      expect(statsB['practiced_total'], 0, reason: 'B 目标没有练习记录');
      expect(statsB['defect_total'], 0, reason: 'B 目标没有缺陷单');
      expect(statsA, isNot(statsB), reason: '切到不同目标统计必须不同');
    });
  });
}
