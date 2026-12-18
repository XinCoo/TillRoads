// 阶段4：`.tillroad` 完整迁移通道的 FFI 真 SQLite 端到端测试。
//
// 链路（全程不 mock）：原始 SQL 造数 → ExportService.buildPayload('2.0')
//   → gzip.encode(utf8.encode(jsonEncode(payload)))
//   → switchToUser('userB') 打开全新空库
//   → importQuestionsLocally(filename: '*.tillroad')
//   → 断言 7 张附加表恢复、身份改写、wire→local 外键翻译、幂等、v1.0 兼容。
//
// 为什么要真库：这 7 张表的价值几乎全在 SQL（建表列、wire id 翻译、冲突跳过、
// 父→子恢复顺序）里，mock 掉 DAO 只能证明函数被调用过，证明不了数据落对了没有。
//
// 注意两个生产行为（不是本测试的 bug）：
//   * importQuestionsLocally 用 `kDemoUserId`（运行时身份）而不是 switchToUser
//     的参数作为恢复行的 user_id，所以测试必须先 setCurrentUserId('userB')。
//   * 导出后的题目行不带 `subject` 文本，v2.0 / v1.0 文件导入空库时，题目自身的
//     科目解析会先兜底建一份「未分类」exam_profile（server_id 为 NULL）。
//     这不是 extraTables 恢复出来的行；因此 v1.0 断言是「6 张表严格为空 +
//     exam_profiles 没有任何 wire 行」，而不是把兜底档案也算作迁移残留。

import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:tillroad_app/config/api_config.dart'
    show kDefaultUserId, kDemoUserId, setCurrentUserId;
import 'package:tillroad_app/config/local_config.dart' show kLocalDbReady;
import 'package:tillroad_app/local/dao/dao_base.dart' show nowIso;
import 'package:tillroad_app/local/local_db.dart';
import 'package:tillroad_app/local/local_import.dart'
    show ImportLocalResult, importQuestionsLocally;
import 'package:tillroad_app/services/export_service.dart' show ExportService;

void main() {
  setUpAll(() {
    sqfliteFfiInit();
    LocalDb.debugFactoryOverride = databaseFactoryFfi;
    kLocalDbReady = true;
  });

  late Directory tempDir;

  setUp(() async {
    tempDir = await Directory.systemTemp.createTemp('tillroad_p4_test_');
    // 必须覆盖「目录」而不是「固定路径」：switchToUser 靠文件名区分账号库，
    // debugPathOverride 会让两个账号共用同一个文件，迁移测试就失去意义。
    LocalDb.debugDirOverride = tempDir.path;
    LocalDb.debugPathOverride = null;
    setCurrentUserId(kDefaultUserId);
    await LocalDb.instance.close();
    await LocalDb.instance.switchToUser('');
    kLocalDbReady = true;
  });

  tearDown(() async {
    await LocalDb.instance.close();
    setCurrentUserId(kDefaultUserId);
    await LocalDb.instance.switchToUser('');
    LocalDb.debugDirOverride = null;
    LocalDb.debugPathOverride = null;
    kLocalDbReady = false;
    if (tempDir.existsSync()) tempDir.deleteSync(recursive: true);
  });

  // ── 测试数据常量 ──────────────────────────────────────────────────────────
  const String kB = 'userB';

  const String kProfileWire = 'p-wire-1';
  const String kSubjectWire = 'sub-wire-1';
  const String kNodeWire = 'node-wire-1';
  const String kQ1Wire = 'q-wire-1';
  const String kQ2Wire = 'q-wire-2';
  const String kSessionWire = 'sess-wire-1';
  const String kAttempt1Wire = 'attempt-wire-1';
  const String kAttempt2Wire = 'attempt-wire-2';
  const String kTicketWire = 'ticket-wire-1';
  const String kActionWire = 'action-wire-1';
  const String kVerifyWire = 'verify-wire-1';
  const String kCycleWire = 'cycle-wire-1';

  const List<String> kExtraKeys = <String>[
    'exam_profiles',
    'practice_sessions',
    'attempts',
    'defect_tickets',
    'actions',
    'verifications',
    'review_cycles',
  ];

  // 源库里的 local_id —— payload 里绝不应出现这些（要求 wire id）。
  const Set<String> kLocalIds = <String>{
    'lp-1',
    'ls-1',
    'ln-1',
    'lq-1',
    'lq-2',
    'lsess-1',
    'la-1',
    'la-2',
    'lt-1',
    'lact-1',
    'lver-1',
  };

  Future<void> rawInsert(
    Database db,
    String table,
    Map<String, Object?> row,
  ) async {
    final String columns = row.keys.join(', ');
    final String marks = List<String>.filled(row.length, '?').join(', ');
    await db.execute(
      'INSERT INTO $table ($columns) VALUES ($marks)',
      row.values.toList(),
    );
  }

  /// 在 default 库（身份 = kDemoUserId / kDefaultUserId）里造齐一张完整快照。
  /// 所有必填列按 lib/local/local_schema.dart 的 CREATE TABLE 填齐。
  Future<Database> seedSource() async {
    final Database db = await LocalDb.instance.database;
    final String now = nowIso();
    final String owner = kDemoUserId;

    await rawInsert(db, 'exam_profiles', <String, Object?>{
      'local_id': 'lp-1',
      'server_id': kProfileWire,
      'sync_state': 0,
      'user_id': owner,
      'exam_type': 'mock',
      'target_label': '阶段4目标',
      'target_score': 600.0,
      'subject_target': '数学',
      'exam_date': '2026-12-01',
      'daily_minutes': 30,
      'source_scope': 'all',
      'baseline': 'baseline-value',
      'status': 'active',
      'created_at': now,
      'updated_at': now,
      'version': 1,
    });
    await rawInsert(db, 'subjects', <String, Object?>{
      'local_id': 'ls-1',
      'server_id': kSubjectWire,
      'sync_state': 0,
      'exam_profile_id': 'lp-1',
      'name': '数学',
      'kind': 'subject',
      'created_at': now,
      'updated_at': now,
      'version': 1,
    });
    await rawInsert(db, 'knowledge_nodes', <String, Object?>{
      'local_id': 'ln-1',
      'server_id': kNodeWire,
      'sync_state': 0,
      'subject_id': 'ls-1',
      'title': '函数',
      'parent_id': null,
      'freq_tag': 'high',
      'weight_to_target': 0.5,
      'created_at': now,
      'updated_at': now,
      'version': 1,
    });

    final String options = jsonEncode(<Map<String, String>>[
      <String, String>{'key': 'A', 'text': '4'},
      <String, String>{'key': 'B', 'text': '6'},
    ]);
    for (final List<Object?> q in <List<Object?>>[
      <Object?>['lq-1', kQ1Wire, '下面的偶数是谁？', 'seed-hash-1'],
      <Object?>['lq-2', kQ2Wire, '下面哪个是质数？', 'seed-hash-2'],
    ]) {
      await rawInsert(db, 'questions', <String, Object?>{
        'local_id': q[0]! as String,
        'server_id': q[1]! as String,
        'sync_state': 0,
        'user_id': owner,
        'subject_id': 'ls-1',
        'knowledge_node_id': 'ln-1',
        'batch_id': null,
        'import_filename': null,
        'type': 'choice',
        'stem': q[2]! as String,
        'options': options,
        'answer': 'B',
        'analysis': '阶段4测试题',
        'formula_text': null,
        'difficulty': 'easy',
        'tags': jsonEncode(<String>['阶段4']),
        'is_subjective': 0,
        'is_official': 0,
        'content_hash': q[3]! as String,
        'generation_meta': null,
        'created_at': now,
        'updated_at': now,
        'deleted_at': null,
        'version': 1,
      });
    }

    await rawInsert(db, 'practice_sessions', <String, Object?>{
      'local_id': 'lsess-1',
      'server_id': kSessionWire,
      'sync_state': 0,
      'user_id': owner,
      // 按要求：subject_id 用 subject 的 server_id（wire）。
      'subject_id': kSubjectWire,
      'knowledge_node_id': kNodeWire,
      'source': 'manual',
      'total': 2,
      'correct': 1,
      'wrong': 1,
      'unjudged': 0,
      'accuracy': 0.5,
      'created_at': now,
      'updated_at': now,
      'version': 1,
    });

    for (final List<Object?> a in <List<Object?>>[
      <Object?>['la-1', kAttempt1Wire, kQ1Wire, 1, 1000, 'B'],
      <Object?>['la-2', kAttempt2Wire, kQ2Wire, 0, 2000, 'A'],
    ]) {
      await rawInsert(db, 'attempts', <String, Object?>{
        'local_id': a[0]! as String,
        'server_id': a[1]! as String,
        'sync_state': 0,
        'question_id': a[2]! as String,
        'user_id': owner,
        'session_id': kSessionWire,
        'is_correct': a[3]! as int,
        'duration_ms': a[4]! as int,
        'answer_text': a[5]! as String,
        'mock_exam_id': null,
        'created_at': now,
        'updated_at': now,
        'version': 1,
      });
    }

    await rawInsert(db, 'defect_tickets', <String, Object?>{
      'local_id': 'lt-1',
      'server_id': kTicketWire,
      'sync_state': 0,
      'user_id': owner,
      'exam_profile_id': kProfileWire,
      'knowledge_node_id': kNodeWire,
      'question_id': kQ1Wire,
      'question_local_id': 'lq-1',
      'stem_snapshot': '下面的偶数是谁？',
      'options_snapshot': options,
      'answer_snapshot': 'B',
      'question_type_snapshot': 'choice',
      'q_type': 'choice',
      'error_layer': 'concept',
      'error_cause': 'misunderstanding',
      'custom_reason': null,
      'priority': 'high',
      'status': 'DRAFT',
      'verification_round': 1,
      'reopen_count': 0,
      'reopen_reason': null,
      'closed_at': null,
      'created_at': now,
      'updated_at': now,
      'version': 1,
    });
    await rawInsert(db, 'actions', <String, Object?>{
      'local_id': 'lact-1',
      'server_id': kActionWire,
      'sync_state': 0,
      'defect_ticket_local_id': 'lt-1',
      'content': '复习函数奇偶性',
      'done': 0,
      'due': '2026-12-20',
      'created_at': now,
      'updated_at': now,
      'version': 1,
    });
    await rawInsert(db, 'verifications', <String, Object?>{
      'local_id': 'lver-1',
      'server_id': kVerifyWire,
      'sync_state': 0,
      'defect_ticket_local_id': 'lt-1',
      'stage': 'V1',
      'round': 1,
      'verify_type': 'reanswer',
      'question_id': kQ1Wire,
      'result': 'pending',
      'evidence': null,
      'verified_at': null,
      'created_at': now,
      'version': 1,
    });
    await rawInsert(db, 'review_cycles', <String, Object?>{
      'server_id': kCycleWire,
      'sync_state': 0,
      'user_id': owner,
      'cycle_type': 'weekly',
      'period': '2026-W50',
      'metrics': jsonEncode(<String, Object?>{'accuracy': 0.5}),
      'completed': 0,
      'created_at': now,
      'updated_at': now,
      'version': 1,
    });
    return db;
  }

  Future<Map<String, Object?>> seededPayload() async {
    await seedSource();
    return ExportService().buildPayload(kDemoUserId);
  }

  List<int> gzipPayload(Map<String, Object?> payload) =>
      gzip.encode(utf8.encode(jsonEncode(payload)));

  Map<String, Object?> wireRow(
    Map<String, Object?> payload,
    String table,
    String wireId,
  ) {
    final List<Object?> rows = payload[table]! as List<Object?>;
    return rows.cast<Map<String, Object?>>().firstWhere(
      (Map<String, Object?> row) => row['id'] == wireId,
      orElse: () => throw StateError('$table 里找不到 wire id $wireId'),
    );
  }

  /// 切到全新 userB 库并执行导入。必须同时切运行时身份：
  /// restoreTillroadTables 写的是 `kDemoUserId`，不是 switchToUser 的参数。
  Future<ImportLocalResult> importIntoUserB(List<int> bytes) async {
    setCurrentUserId(kB);
    await LocalDb.instance.switchToUser(kB);
    await LocalDb.instance.database; // 懒开：确保是一张全新空库
    return importQuestionsLocally(filename: 'snapshot.tillroad', bytes: bytes);
  }

  Future<Database> dbB() => LocalDb.instance.database;

  Future<List<Map<String, Object?>>> queryB(
    String table, {
    String? where,
    List<Object?>? whereArgs,
    String? orderBy,
  }) async => (await dbB()).query(
    table,
    where: where,
    whereArgs: whereArgs,
    orderBy: orderBy,
  );

  Future<Map<String, int>> countB() async {
    final Map<String, int> counts = <String, int>{};
    for (final String table in <String>[
      'exam_profiles',
      'practice_sessions',
      'attempts',
      'defect_tickets',
      'actions',
      'verifications',
      'review_cycles',
    ]) {
      counts[table] = (await queryB(table)).length;
    }
    return counts;
  }

  // ── ① payload 结构 ────────────────────────────────────────────────────────
  test('① 2.0 payload 顶层数组齐全，7 张新表各 ≥1 行', () async {
    final Map<String, Object?> payload = await seededPayload();

    expect(payload['version'], '2.0');
    for (final String key in <String>[
      'subjects',
      'knowledge_nodes',
      'questions',
      ...kExtraKeys,
    ]) {
      expect(payload[key], isA<List<Object?>>(), reason: '缺少顶层数组 $key');
    }
    expect((payload['questions']! as List<Object?>).length, 2);
    for (final String key in kExtraKeys) {
      expect(
        (payload[key]! as List<Object?>).length,
        greaterThanOrEqualTo(1),
        reason: '$key 应有至少一行',
      );
    }
  });

  // ── ② wire id 与外键改写 ──────────────────────────────────────────────────
  test('② 附加表 id 是 wire（server_id ?? local_id），外键已按 wire 改写', () async {
    final Map<String, Object?> payload = await seededPayload();

    for (final String key in kExtraKeys) {
      for (final Object? item in payload[key]! as List<Object?>) {
        final Object? id = (item as Map<String, Object?>)['id'];
        expect(id, isNotNull, reason: '$key 有行缺少 id');
        expect(
          kLocalIds.contains(id),
          isFalse,
          reason: '$key 的 id=$id 仍是源库 local_id',
        );
      }
    }
    expect(wireRow(payload, 'exam_profiles', kProfileWire)['id'], kProfileWire);
    expect(wireRow(payload, 'review_cycles', kCycleWire)['id'], kCycleWire);

    final Map<String, Object?> q1 = wireRow(payload, 'questions', kQ1Wire);
    expect(q1['subject_id'], kSubjectWire);
    expect(q1['knowledge_node_id'], kNodeWire);

    final Map<String, Object?> attempt = wireRow(
      payload,
      'attempts',
      kAttempt1Wire,
    );
    expect(attempt['question_id'], kQ1Wire);
    expect(attempt['session_id'], kSessionWire);

    final Map<String, Object?> ticket = wireRow(
      payload,
      'defect_tickets',
      kTicketWire,
    );
    expect(ticket['exam_profile_id'], kProfileWire);
    expect(ticket['question_id'], kQ1Wire);
    expect(ticket['question_local_id'], kQ1Wire);

    final Map<String, Object?> action = wireRow(
      payload,
      'actions',
      kActionWire,
    );
    expect(action['defect_ticket_local_id'], kTicketWire);
    final Map<String, Object?> verification = wireRow(
      payload,
      'verifications',
      kVerifyWire,
    );
    expect(verification['defect_ticket_local_id'], kTicketWire);
  });

  // ── ③ gzip → 切全新库 → 导入 ─────────────────────────────────────────────
  test('③ gzip 后的 .tillroad 在全新 userB 库导入成功（added == 2）', () async {
    final Map<String, Object?> payload = await seededPayload();
    final List<int> bytes = gzipPayload(payload);
    expect(bytes.isNotEmpty, isTrue);

    final ImportLocalResult result = await importIntoUserB(bytes);
    expect(result.error, isNull, reason: '导入不应报错：${result.error}');
    expect(result.added, 2, reason: '两道题应新增：${result.toString()}');
    expect(result.duplicated, 0);

    expect((await queryB('questions')).length, 2);
    expect(kDemoUserId, kB, reason: '导入时的运行时身份应已切到 userB');
  });

  // ── ④ 七张表落库内容 ─────────────────────────────────────────────────────
  test('④ 7 张新表行数/字段/user_id/外键关联全部正确', () async {
    final Map<String, Object?> payload = await seededPayload();
    final ImportLocalResult result = await importIntoUserB(
      gzipPayload(payload),
    );
    expect(result.error, isNull, reason: '${result.error}');
    expect(result.added, 2);

    final List<Map<String, Object?>> importedQuestions = await queryB(
      'questions',
      where: 'user_id = ?',
      whereArgs: <Object?>[kB],
    );
    expect(importedQuestions.length, 2);
    final Set<Object?> questionLocalIds = importedQuestions
        .map((Map<String, Object?> row) => row['local_id'])
        .toSet();
    expect(questionLocalIds.length, 2);

    // A6：目录表随 .tillroad 一起恢复，题目按 wire id 命中真实目录行，
    // 不再落「未分类」兜底（subject_id / knowledge_node_id 均为 wire 恒等映射）。
    for (final Map<String, Object?> q in importedQuestions) {
      expect(
        q['subject_id'],
        kSubjectWire,
        reason: 'A6：题目应命中恢复的科目目录行：${q['subject_id']}',
      );
      expect(
        q['knowledge_node_id'],
        kNodeWire,
        reason: 'A6：题目应命中恢复的考点目录行：${q['knowledge_node_id']}',
      );
    }
    expect(
      (await queryB(
        'subjects',
        where: 'local_id = ?',
        whereArgs: <Object?>[kSubjectWire],
      )).length,
      1,
      reason: 'A6：科目目录行应恢复',
    );
    expect(
      (await queryB(
        'knowledge_nodes',
        where: 'local_id = ?',
        whereArgs: <Object?>[kNodeWire],
      )).length,
      1,
      reason: 'A6：考点目录行应恢复',
    );

    // exam_profiles：兜底档案 + 从文件恢复的那一行；wire 行唯一。
    final List<Map<String, Object?>> profiles = await queryB(
      'exam_profiles',
      where: 'server_id = ?',
      whereArgs: <Object?>[kProfileWire],
    );
    expect(profiles.length, 1, reason: 'wire 档案应恰好恢复一行');
    final Map<String, Object?> profile = profiles.first;
    final Object? profileLocalId = profile['local_id'];
    expect(profile['user_id'], kB);
    expect(profile['target_label'], '阶段4目标');
    expect(profile['status'], 'active');
    expect(
      (await queryB('exam_profiles'))
          .every((Map<String, Object?> row) => row['user_id'] == kB),
      isTrue,
      reason: 'exam_profiles 不应残留 userA 身份',
    );

    // practice_sessions：1 行，字段与身份正确。
    final List<Map<String, Object?>> sessions = await queryB(
      'practice_sessions',
    );
    expect(sessions.length, 1);
    final Map<String, Object?> session = sessions.first;
    expect(session['server_id'], kSessionWire);
    expect(session['user_id'], kB);
    expect(session['total'], 2);
    expect(session['correct'], 1);
    expect(session['accuracy'], 0.5);
    // 源库里的 subject wire 在本库没有对应目录行，按恢复器口径保留原 wire id。
    expect(session['subject_id'], kSubjectWire);

    // attempts：2 行，question_id 指向刚导入的题，session_id 指向刚恢复的会话。
    final List<Map<String, Object?>> attempts = await queryB(
      'attempts',
      orderBy: 'server_id',
    );
    expect(attempts.length, 2);
    for (final Map<String, Object?> attempt in attempts) {
      expect(attempt['user_id'], kB);
      expect(
        questionLocalIds.contains(attempt['question_id']),
        isTrue,
        reason: 'attempts.question_id 未翻译到本库题目：${attempt['question_id']}',
      );
      expect(attempt['session_id'], session['local_id']);
    }
    expect(attempts.first['server_id'], kAttempt1Wire);
    expect(attempts.first['duration_ms'], 1000);
    expect(attempts.first['is_correct'], 1);

    // defect_tickets：exam_profile_id / question_id 都翻译到本库行。
    final List<Map<String, Object?>> tickets = await queryB('defect_tickets');
    expect(tickets.length, 1);
    final Map<String, Object?> ticket = tickets.first;
    expect(ticket['user_id'], kB);
    expect(ticket['server_id'], kTicketWire);
    expect(ticket['exam_profile_id'], profileLocalId);
    expect(questionLocalIds.contains(ticket['question_id']), isTrue);
    expect(questionLocalIds.contains(ticket['question_local_id']), isTrue);
    expect(ticket['error_layer'], 'concept');
    expect(ticket['priority'], 'high');
    final Object? ticketLocalId = ticket['local_id'];

    // actions / verifications：defect_ticket_local_id 指向刚恢复的缺陷单。
    final List<Map<String, Object?>> actions = await queryB('actions');
    expect(actions.length, 1);
    expect(actions.first['server_id'], kActionWire);
    expect(actions.first['defect_ticket_local_id'], ticketLocalId);
    expect(actions.first['content'], '复习函数奇偶性');

    final List<Map<String, Object?>> verifications = await queryB(
      'verifications',
    );
    expect(verifications.length, 1);
    expect(verifications.first['server_id'], kVerifyWire);
    expect(verifications.first['defect_ticket_local_id'], ticketLocalId);
    expect(verifications.first['stage'], 'V1');
    // 设计如此：verifications.question_id 保留文件原值，不做 wire→local 翻译。
    expect(verifications.first['question_id'], kQ1Wire);

    // review_cycles：主键即 wire id，原样保留。
    final List<Map<String, Object?>> cycles = await queryB('review_cycles');
    expect(cycles.length, 1);
    expect(cycles.first['server_id'], kCycleWire);
    expect(cycles.first['user_id'], kB);
    expect(cycles.first['cycle_type'], 'weekly');
    expect(cycles.first['period'], '2026-W50');
    expect(cycles.first['completed'], 0);
  });

  // ── ⑤ 幂等 ────────────────────────────────────────────────────────────────
  test('⑤ 同一文件重复导入：题目判重、7 张新表不再插入', () async {
    final List<int> bytes = gzipPayload(await seededPayload());
    final ImportLocalResult first = await importIntoUserB(bytes);
    expect(first.error, isNull);
    expect(first.added, 2);
    final Map<String, int> before = await countB();

    final ImportLocalResult second = await importQuestionsLocally(
      filename: 'snapshot.tillroad',
      bytes: bytes,
    );
    expect(second.error, isNull, reason: '${second.error}');
    expect(second.added, 0, reason: '第二次不应新增题目：${second.toString()}');
    expect(second.duplicated, 2);
    expect((await queryB('questions')).length, 2);
    expect(await countB(), before, reason: '7 张新表行数不应变化');
  });

  // ── ⑥ v1.0 兼容 ───────────────────────────────────────────────────────────
  test('⑥ v1.0 文件只带三张基础表：题目正常导入，无附加表恢复行', () async {
    final Map<String, Object?> payload = await seededPayload();
    final Map<String, Object?> legacy = <String, Object?>{
      'version': '1.0',
      'exported_at': payload['exported_at'],
      'user': payload['user'],
      'subjects': payload['subjects'],
      'knowledge_nodes': payload['knowledge_nodes'],
      'questions': payload['questions'],
    };
    // 防御：legacy 里绝不能混进 2.0 的键。
    for (final String key in kExtraKeys) {
      expect(legacy.containsKey(key), isFalse);
    }

    final ImportLocalResult result = await importIntoUserB(gzipPayload(legacy));
    expect(result.error, isNull, reason: '${result.error}');
    expect(result.added, 2);
    expect(
      (await queryB(
        'questions',
        where: 'user_id = ?',
        whereArgs: <Object?>[kB],
      )).length,
      2,
      reason: 'v1.0 的题目应正常导入',
    );

    // 这 6 张表不由题目解析写入，必须严格为空。
    for (final String table in <String>[
      'practice_sessions',
      'attempts',
      'defect_tickets',
      'actions',
      'verifications',
      'review_cycles',
    ]) {
      expect((await queryB(table)).isEmpty, isTrue, reason: 'v1.0 不应恢复 $table');
    }
    final List<Map<String, Object?>> profiles = await queryB('exam_profiles');
    expect(
      profiles.every((Map<String, Object?> row) => row['server_id'] == null),
      isTrue,
      reason: 'v1.0 不应恢复任何 wire 档案（只允许导入自身建的兜底档案）',
    );
    expect(
      profiles.every((Map<String, Object?> row) => row['user_id'] == kB),
      isTrue,
    );
  });

  // ── ⑦ A7：单表恢复失败只记 warning，不影响题目与其他表 ──────────────────────
  test('⑦ A7：附加表恢复失败收集到 warnings，题目主结果不变', () async {
    final Map<String, Object?> payload = await seededPayload();
    setCurrentUserId(kB);
    await LocalDb.instance.switchToUser(kB);
    final Database db = await LocalDb.instance.database;
    // 用触发器强制 actions 表插入失败，验证逐表隔离：失败表记告警、其余表照常恢复。
    await db.execute('''
      CREATE TRIGGER fail_actions BEFORE INSERT ON actions
      BEGIN
        SELECT RAISE(ABORT, 'forced actions failure');
      END;
    ''');

    final ImportLocalResult result = await importQuestionsLocally(
      filename: 'snapshot.tillroad',
      bytes: gzipPayload(payload),
    );
    expect(result.error, isNull, reason: '${result.error}');
    expect(result.added, 2, reason: '题目主结果不应受附加表失败影响');
    expect(result.warnings, isNotEmpty, reason: '应收集到恢复失败告警');
    expect(
      result.warnings.any((String w) => w.contains('actions')),
      isTrue,
      reason: '告警应指明失败的表：${result.warnings}',
    );
    // 其他表不受影响：exam_profiles / defect_tickets 仍恢复。
    expect(
      (await queryB(
        'exam_profiles',
        where: 'server_id = ?',
        whereArgs: <Object?>[kProfileWire],
      )).length,
      1,
    );
    expect((await queryB('defect_tickets')).length, 1);
  });
}
