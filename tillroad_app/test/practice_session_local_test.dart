// 阶段2b-2：练习会话落库的纯本地验收。
//
// 覆盖：交卷写 practice_sessions / attempts、重复 sessionId 不冲突、
// 历史列表按用户隔离与分页、详情按 question_id(server/local) 回填题干、
// questions.mastery 三态、未掌握题入队本地缺陷单。

import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:tillroad_app/api/practice_api.dart' show PracticeLocalAnswer;
import 'package:tillroad_app/config/local_config.dart' show kLocalDbReady;
import 'package:tillroad_app/local/dao/dao_base.dart' show SyncState;
import 'package:tillroad_app/local/dao/question_dao.dart' show QuestionDao;
import 'package:tillroad_app/local/local_db.dart' show LocalDb;
import 'package:tillroad_app/local/local_practice.dart'
    show
        loadLocalPracticeSessionDetail,
        loadLocalPracticeSessions,
        persistPracticeSessionLocally;
import 'package:tillroad_app/local/write_queue.dart' show WriteQueue;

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
    tempDir = await Directory.systemTemp.createTemp('tillroad_practice_s_test_');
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

  Future<Database> openDb() => LocalDb.instance.database;

  Future<void> seedQuestion(
    Database db, {
    required String localId,
    required String userId,
    String? serverId,
    String stem = '题干',
    String answer = 'A',
    String? options,
  }) {
    return db.insert('questions', <String, Object?>{
      'local_id': localId,
      'server_id': serverId,
      'sync_state': SyncState.synced,
      'user_id': userId,
      'type': 'choice',
      'stem': stem,
      'options': options,
      'answer': answer,
      'analysis': '解析-$localId',
      'content_hash': 'hash-$localId',
      'created_at': '2026-12-15T00:00:00.000Z',
      'updated_at': '2026-12-15T00:00:00.000Z',
    });
  }

  PracticeLocalAnswer answer(
    String questionId,
    bool? isCorrect, {
    String userAnswer = 'A',
  }) {
    return PracticeLocalAnswer(
      questionId: questionId,
      userAnswer: userAnswer,
      correctAnswer: 'A',
      isCorrect: isCorrect,
      hasAnswer: true,
    );
  }

  test('① 交卷落库：会话一行、逐题三行、统计与 accuracy 一致', () async {
    final Database db = await openDb();
    await seedQuestion(db, localId: 'q-1', userId: 'u-A');
    await seedQuestion(db, localId: 'q-2', userId: 'u-A');
    await seedQuestion(db, localId: 'q-3', userId: 'u-A');

    final result = await persistPracticeSessionLocally(
      userId: 'u-A',
      sessionId: 'session-1',
      answers: <PracticeLocalAnswer>[
        answer('q-1', true),
        answer('q-2', true, userAnswer: 'B'),
        answer('q-3', false, userAnswer: 'C'),
      ],
      subjectId: 'subject-math',
      knowledgeNodeId: 'node-1',
      source: 'mine',
      durationsMs: <int?>[100, 200, 300],
    );

    expect(result.sessionId, 'session-1');
    expect(result.total, 3);
    expect(result.correct, 2);
    expect(result.wrong, 1);
    expect(result.unjudged, 0);
    expect(result.accuracy, closeTo(66.7, 0.001));

    final List<Map<String, Object?>> sessions =
        await db.query('practice_sessions');
    expect(sessions, hasLength(1));
    expect(sessions.first['local_id'], 'session-1');
    expect(sessions.first['user_id'], 'u-A');
    expect(sessions.first['subject_id'], 'subject-math');
    expect(sessions.first['knowledge_node_id'], 'node-1');
    expect(sessions.first['source'], 'mine');
    expect(sessions.first['total'], 3);
    expect(sessions.first['correct'], 2);
    expect(sessions.first['wrong'], 1);
    expect((sessions.first['accuracy'] as num).toDouble(), closeTo(66.7, 0.001));
    expect(sessions.first['sync_state'], SyncState.pendingCreate);
    expect(sessions.first['version'], 1);

    final List<Map<String, Object?>> attempts = await db.query('attempts');
    expect(attempts, hasLength(3));
    expect(
      attempts.map((Map<String, Object?> r) => r['session_id']).toSet(),
      <Object?>{'session-1'},
    );
    expect(
      attempts.map((Map<String, Object?> r) => r['user_id']).toSet(),
      <Object?>{'u-A'},
    );
    final List<int> flags = attempts
        .map((Map<String, Object?> r) => r['is_correct'] as int)
        .toList()
      ..sort();
    expect(flags, <int>[0, 1, 1]);
    expect(
      attempts
          .map((Map<String, Object?> r) => r['answer_text'] as String)
          .toList()
          .toSet(),
      <String>{'A', 'B', 'C'},
    );
    expect(
      attempts
          .map((Map<String, Object?> r) => r['duration_ms'] as int?)
          .toList()
          .toSet(),
      <int?>{100, 200, 300},
    );
  });

  test('② 重复 sessionId 只替换会话行，不抛冲突异常', () async {
    final Database db = await openDb();
    await persistPracticeSessionLocally(
      userId: 'u-A',
      sessionId: 'dup-session',
      answers: <PracticeLocalAnswer>[answer('q-1', true)],
    );
    final result = await persistPracticeSessionLocally(
      userId: 'u-A',
      sessionId: 'dup-session',
      answers: <PracticeLocalAnswer>[answer('q-2', false)],
    );

    expect(result.correct, 0);
    expect(result.wrong, 1);
    final List<Map<String, Object?>> sessions = await db.query(
      'practice_sessions',
      where: 'local_id = ?',
      whereArgs: <Object?>['dup-session'],
    );
    expect(sessions, hasLength(1));
    expect(sessions.first['correct'], 0);
    expect(sessions.first['wrong'], 1);
    // insert 用 replace，老的 attempt 行不会回滚删除 —— 明确记录当前行为。
    expect(await db.query('attempts'), hasLength(2));
  });

  test('③ 历史列表按用户隔离、created_at 倒序、limit/offset 生效', () async {
    final Database db = await openDb();
    await persistPracticeSessionLocally(
      userId: 'u-A',
      sessionId: 's-a-new',
      answers: <PracticeLocalAnswer>[answer('q-1', true)],
    );
    await persistPracticeSessionLocally(
      userId: 'u-A',
      sessionId: 's-a-old',
      answers: <PracticeLocalAnswer>[answer('q-2', false)],
    );
    await persistPracticeSessionLocally(
      userId: 'u-B',
      sessionId: 's-b',
      answers: <PracticeLocalAnswer>[answer('q-3', true)],
    );
    // 三次写入同一秒，手工拉开 created_at 以验证排序口径。
    await db.update(
      'practice_sessions',
      <String, Object?>{'created_at': '2026-12-16T00:00:00.000Z'},
      where: 'local_id = ?',
      whereArgs: <Object?>['s-a-new'],
    );
    await db.update(
      'practice_sessions',
      <String, Object?>{'created_at': '2026-12-14T00:00:00.000Z'},
      where: 'local_id = ?',
      whereArgs: <Object?>['s-a-old'],
    );
    await db.update(
      'practice_sessions',
      <String, Object?>{'created_at': '2026-12-17T00:00:00.000Z'},
      where: 'local_id = ?',
      whereArgs: <Object?>['s-b'],
    );

    final a = await loadLocalPracticeSessions('u-A');
    expect(a.map((s) => s.id).toList(), <String>['s-a-new', 's-a-old']);
    expect(a.first.total, 1);
    expect(a.first.accuracy, 100.0);

    final page = await loadLocalPracticeSessions('u-A', limit: 1, offset: 1);
    expect(page, hasLength(1));
    expect(page.first.id, 's-a-old');

    final b = await loadLocalPracticeSessions('u-B');
    expect(b.map((s) => s.id).toList(), <String>['s-b']);
  });

  test('④ 详情：server_id 解析题干/选项/isMine，越权与不存在返回 null', () async {
    final Database db = await openDb();
    await seedQuestion(
      db,
      localId: 'local-q-1',
      serverId: 'srv-q-1',
      userId: 'u-A',
      stem: '这是服务器 id 的题',
      options: jsonEncode(<Map<String, Object?>>[
        <String, Object?>{'key': 'A', 'text': '甲是乙的充分条件'},
        <String, Object?>{'key': 'B', 'text': '甲是乙的必要条件'},
      ]),
    );
    await persistPracticeSessionLocally(
      userId: 'u-A',
      sessionId: 's-detail',
      answers: <PracticeLocalAnswer>[answer('srv-q-1', true)],
      durationsMs: <int?>[123],
    );

    final detail = await loadLocalPracticeSessionDetail('s-detail', 'u-A');
    expect(detail, isNotNull);
    expect(detail!.session.id, 's-detail');
    expect(detail.session.total, 1);
    expect(detail.answers, hasLength(1));
    final a = detail.answers.first;
    expect(a.questionId, 'srv-q-1');
    expect(a.stem, '这是服务器 id 的题');
    expect(a.type, 'choice');
    expect(a.options.map((o) => o.key).toList(), <String>['A', 'B']);
    expect(a.userAnswer, 'A');
    expect(a.correctAnswer, 'A');
    expect(a.analysis, '解析-local-q-1');
    expect(a.isCorrect, isTrue);
    expect(a.durationMs, 123);
    expect(a.isMine, isTrue);

    expect(await loadLocalPracticeSessionDetail('missing', 'u-A'), isNull);
    expect(await loadLocalPracticeSessionDetail('s-detail', 'u-B'), isNull);
  });

  test('⑤ 掌握度三态：true→1、false→0、null→NULL', () async {
    final Database db = await openDb();
    await seedQuestion(db, localId: 'mastery-q', userId: 'u-A');
    const QuestionDao dao = QuestionDao();

    expect(await dao.getMastery(db, 'mastery-q'), isNull);
    await dao.setMastery(db, 'mastery-q', true);
    expect(await dao.getMastery(db, 'mastery-q'), isTrue);
    var rows = await db.query(
      'questions',
      columns: <String>['mastery'],
      where: 'local_id = ?',
      whereArgs: <Object?>['mastery-q'],
    );
    expect(rows.first['mastery'], 1);

    await dao.setMastery(db, 'mastery-q', false);
    expect(await dao.getMastery(db, 'mastery-q'), isFalse);
    rows = await db.query(
      'questions',
      columns: <String>['mastery'],
      where: 'local_id = ?',
      whereArgs: <Object?>['mastery-q'],
    );
    expect(rows.first['mastery'], 0);

    await dao.setMastery(db, 'mastery-q', null);
    expect(await dao.getMastery(db, 'mastery-q'), isNull);
    rows = await db.query(
      'questions',
      columns: <String>['mastery'],
      where: 'local_id = ?',
      whereArgs: <Object?>['mastery-q'],
    );
    expect(rows.first['mastery'], isNull);
  });

  test('⑥ 未掌握题入队本地缺陷单（defect_tickets 落一行）', () async {
    final Database db = await openDb();
    await seedQuestion(
      db,
      localId: 'defect-local-q',
      serverId: 'defect-srv-q',
      userId: 'u-A',
    );

    final queued = await WriteQueue.enqueueCreateDefect(
      userId: 'u-A',
      examProfileId: 'ep-1',
      qType: '练习题',
      errorCause: '练习中未掌握，需复习',
      errorLayer: '识别',
      questionId: 'defect-srv-q',
      questionLocalId: 'defect-local-q',
    );
    expect(queued.status, isNotNull);

    final List<Map<String, Object?>> tickets = await db.query(
      'defect_tickets',
      where: 'question_id = ?',
      whereArgs: <Object?>['defect-srv-q'],
    );
    expect(tickets, hasLength(1));
    expect(tickets.first['q_type'], '练习题');
    expect(tickets.first['error_cause'], '练习中未掌握，需复习');
    // 当前 WriteQueue 实现 sync_state 恒 synced、op_id 恒 0，
    // 不会写 pending_operations；本用例只验证本地缺陷单行已落。
  });
}
