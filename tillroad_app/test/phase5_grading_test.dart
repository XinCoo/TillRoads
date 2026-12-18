// 阶段5 · 判分引擎回归测试。
//
// A/B 组为纯 Dart 用例（直接调 grading_engine，不开库）；
// C 组用 sqflite_common_ffi 真库覆盖 v8→v9 加列、DAO 过滤与改判落库。
//
// 与任务描述的三处 API 差异（一律以 lib/local/grading_engine.dart 源码为准）：
//   · 源码没有 AnswerMode 枚举 / parseAnswerMode；answerMode 是 String
//     （'objective' / 'subjective'），由 AnswerSpec.answerMode 读写。
//   · gradeQuestion 的签名要求 `required String stem`（用于数空位标记），
//     任务描述里漏了这个参数；answer 是可选 String?。
//   · restoreVerdict 的 isCorrect 恒为 null（历史 is_correct 由调用方从
//     attempts 列水合），它只返回 grade_meta 快照与命中文案；因此「快照不漂移」
//     断言比较的是 meta/display，isCorrect 恒等 null 也一并断言并注释。

import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'package:tillroad_app/config/local_config.dart' show kLocalDbReady;
import 'package:tillroad_app/local/dao/dao_base.dart' show Col, SyncState;
import 'package:tillroad_app/local/dao/practice_dao.dart' show AttemptsDao;
import 'package:tillroad_app/local/dao/question_dao.dart'
    show LocalQuestion, LocalQuestionSource, QuestionDao;
import 'package:tillroad_app/local/grading_engine.dart';
import 'package:tillroad_app/local/local_db.dart' show LocalDb;
import 'package:tillroad_app/local/local_schema.dart'
    show kLocalSchemaStatements, kLocalSchemaVersion;

/// 3 个全角括号空位：`countBlankMarkers` 用 `（\s*）` 数出 3 个。
const String _stem3 = '（ ）（ ）（ ）';
const String _ts = '2026-12-18T00:00:00.000Z';

/// 5 要点 rubric：1 个 required（token 甲）+ 4 个 optional。
/// pass_ratio=0.8，因此 4/5 命中即可过阈值，但仍必须 required 全中。
AnswerSpec _rubricSpec() {
  return parseAnswerSpec(<String, Object?>{
    'answer_mode': 'objective',
    'review_status': 'approved',
    'rubric': <String, Object?>{
      'pass_ratio': 0.8,
      'points': <Map<String, Object?>>[
        <String, Object?>{
          'key': 'r-甲',
          'tokens': <String>['甲'],
          'required': true,
        },
        <String, Object?>{
          'key': 'o-乙',
          'tokens': <String>['乙'],
        },
        <String, Object?>{
          'key': 'o-丙',
          'tokens': <String>['丙'],
        },
        <String, Object?>{
          'key': 'o-丁',
          'tokens': <String>['丁'],
        },
        <String, Object?>{
          'key': 'o-戊',
          'tokens': <String>['戊'],
        },
      ],
    },
  })!;
}

void main() {
  final DateTime now = DateTime.utc(2026, 12, 18, 0, 0, 0);

  setUpAll(() {
    sqfliteFfiInit();
    LocalDb.debugFactoryOverride = databaseFactoryFfi;
  });

  late Directory tempDir;
  late String dbPath;

  setUp(() async {
    SharedPreferences.setMockInitialValues(<String, Object>{});
    tempDir = await Directory.systemTemp.createTemp('tillroad_phase5_test_');
    dbPath = p.join(tempDir.path, 'test.db');
    LocalDb.debugPathOverride = dbPath;
    await LocalDb.instance.close();
    kLocalDbReady = true;
  });

  tearDown(() async {
    await LocalDb.instance.close();
    LocalDb.debugPathOverride = null;
    kLocalDbReady = false;
    if (tempDir.existsSync()) tempDir.deleteSync(recursive: true);
  });

  Future<Database> openDb() => LocalDb.instance.database;

  Future<int> seedQuestion(
    Database db,
    String localId, {
    required String userId,
    String type = 'choice',
    String stem = '题干',
    String? answer,
    String? answerSpec,
    String createdAt = _ts,
  }) {
    return db.insert('questions', <String, Object?>{
      Col.localId: localId,
      Col.serverId: null,
      Col.syncState: SyncState.synced,
      'user_id': userId,
      'subject_id': 'subject-1',
      'type': type,
      'stem': stem,
      'answer': answer,
      'content_hash': 'hash-$localId',
      'is_official': 0,
      'answer_spec': answerSpec,
      Col.createdAt: createdAt,
      Col.updatedAt: createdAt,
      Col.version: 1,
    });
  }

  Future<int> seedAttempt(
    Database db,
    String localId, {
    required String userId,
    required String questionId,
    String sessionId = 's-1',
    String? answerText,
    bool? isCorrect,
    String? gradeMeta,
    String createdAt = _ts,
  }) {
    return db.insert('attempts', <String, Object?>{
      Col.localId: localId,
      Col.serverId: null,
      Col.syncState: SyncState.synced,
      'question_id': questionId,
      'user_id': userId,
      'session_id': sessionId,
      'is_correct': isCorrect == null ? null : (isCorrect ? 1 : 0),
      'answer_text': answerText,
      'grade_meta': gradeMeta,
      Col.createdAt: createdAt,
      Col.updatedAt: createdAt,
      Col.version: 1,
    });
  }

  // ── A. 纯判分（无 FFI，直接 gradeQuestion） ──────────────────────────────
  group('A 纯判分 gradeQuestion', () {
    test('A1 multi 集合等价：顺序不同仍判对', () {
      final GradeResult r = gradeQuestion(
        type: 'multi',
        stem: '选择正确项',
        answer: 'ABC',
        userAnswer: 'BCA',
        now: now,
      );
      expect(r.isCorrect, isTrue);
      expect(r.isAuto, isTrue);
      expect(r.hit, 1);
      expect(r.total, 1);
      expect(r.meta.blanks.single.hit, isTrue);
      expect(r.meta.gradedAt, now.toIso8601String());
    });

    test('A2 multi 错选/漏选都判错', () {
      final GradeResult extra = gradeQuestion(
        type: 'multi',
        stem: '选择正确项',
        answer: 'ABC',
        userAnswer: 'ABCD',
        now: now,
      );
      final GradeResult missing = gradeQuestion(
        type: 'multi',
        stem: '选择正确项',
        answer: 'ABC',
        userAnswer: 'AB',
        now: now,
      );
      expect(extra.isCorrect, isFalse);
      expect(extra.meta.blanks.single.hit, isFalse);
      expect(missing.isCorrect, isFalse);
      expect(missing.meta.blanks.single.hit, isFalse);
    });

    test('A3 fill 单空精确 + 归一化（空格/全角空格/书名号）', () {
      const String answer = '张江模力社区';
      final GradeResult plain = gradeQuestion(
        type: 'fill',
        stem: '____',
        answer: answer,
        userAnswer: ' 张江模力社区 ',
        now: now,
      );
      final GradeResult fullwidthSpace = gradeQuestion(
        type: 'fill',
        stem: '____',
        answer: answer,
        userAnswer: '　张江模力社区　',
        now: now,
      );
      final GradeResult quoted = gradeQuestion(
        type: 'fill',
        stem: '____',
        answer: answer,
        userAnswer: '《张江模力社区》',
        now: now,
      );
      final GradeResult wrong = gradeQuestion(
        type: 'fill',
        stem: '____',
        answer: answer,
        userAnswer: '张江模力',
        now: now,
      );
      expect(plain.isCorrect, isTrue);
      expect(fullwidthSpace.isCorrect, isTrue);
      expect(quoted.isCorrect, isTrue);
      expect(wrong.isCorrect, isFalse);
    });

    test('A4 fill 多空按位置：同序命中，乱序判错', () {
      final GradeResult ok = gradeQuestion(
        type: 'fill',
        stem: _stem3,
        answer: '甲|乙|丙',
        userAnswer: '甲|乙|丙',
        now: now,
      );
      final GradeResult swapped = gradeQuestion(
        type: 'fill',
        stem: _stem3,
        answer: '甲|乙|丙',
        userAnswer: '乙|甲|丙',
        now: now,
      );
      expect(ok.isCorrect, isTrue);
      expect(ok.hit, 3);
      expect(ok.total, 3);
      expect(swapped.isCorrect, isFalse);
      expect(swapped.hit, 1);
      expect(swapped.meta.blanks.map((BlankGrade b) => b.hit).toList(), <bool>[
        false,
        false,
        true,
      ]);
    });

    test('A5 spec 列举 accept + blanks_unordered 多重集匹配', () {
      final AnswerSpec unordered = parseAnswerSpec(<String, Object?>{
        'answer_mode': 'objective',
        'review_status': 'approved',
        'blanks_unordered': true,
        'blanks': <Map<String, Object?>>[
          <String, Object?>{
            'canonical': '甲',
            'accept': <String>['A', '甲'],
            'tokens': <String>['甲'],
          },
          <String, Object?>{
            'canonical': '乙',
            'accept': <String>['B', '乙'],
            'tokens': <String>['乙'],
          },
          <String, Object?>{
            'canonical': '丙',
            'accept': <String>['C', '丙'],
            'tokens': <String>['丙'],
          },
        ],
      })!;
      expect(unordered.approved, isTrue);
      expect(unordered.isObjective, isTrue);

      final GradeResult hit = gradeQuestion(
        type: 'fill',
        stem: _stem3,
        answer: '甲|乙|丙',
        userAnswer: '丙|A|乙',
        spec: unordered,
        now: now,
      );
      expect(hit.isCorrect, isTrue);
      expect(hit.hit, 3);
      expect(hit.meta.specFingerprint, unordered.fingerprint);

      // 对照：同一 spec 关掉 blanks_unordered 后按位置比对即失配。
      final AnswerSpec ordered = parseAnswerSpec(<String, Object?>{
        ...unordered.toJson(),
        'blanks_unordered': false,
      })!;
      final GradeResult miss = gradeQuestion(
        type: 'fill',
        stem: _stem3,
        answer: '甲|乙|丙',
        userAnswer: '丙|A|乙',
        spec: ordered,
        now: now,
      );
      expect(miss.isCorrect, isFalse);
    });

    test('A6 段数不匹配回退：按单输入框比对整串且不崩', () {
      final GradeResult partial = gradeQuestion(
        type: 'fill',
        stem: '____',
        answer: '甲|乙|丙',
        userAnswer: '甲',
        now: now,
      );
      expect(partial.meta.blanks, hasLength(1));
      expect(partial.total, 1);
      expect(partial.isCorrect, isFalse);

      final GradeResult whole = gradeQuestion(
        type: 'fill',
        stem: '____',
        answer: '甲|乙|丙',
        userAnswer: '甲|乙|丙',
        now: now,
      );
      expect(whole.isCorrect, isTrue);
    });

    test('A7 spec=null 兜底：choice/judge 整串比对，fill 归一化，主观回退自评', () {
      expect(
        gradeQuestion(
          type: 'choice',
          stem: '单选',
          answer: 'Ａ',
          userAnswer: 'a',
          now: now,
        ).isCorrect,
        isTrue,
      );
      expect(
        gradeQuestion(
          type: 'choice',
          stem: '单选',
          answer: 'A',
          userAnswer: 'B',
          now: now,
        ).isCorrect,
        isFalse,
      );
      expect(
        gradeQuestion(
          type: 'judge',
          stem: '判断',
          answer: '正确',
          userAnswer: '正确',
          now: now,
        ).isCorrect,
        isTrue,
      );
      expect(
        gradeQuestion(
          type: 'fill',
          stem: '____',
          answer: '70周年纪念日',
          userAnswer: '70周年',
          now: now,
        ).isCorrect,
        isTrue,
      );

      const String stem = '简述你的理解';
      expect(
        gradeQuestion(
          type: 'subjective',
          stem: stem,
          userAnswer: '任意作答',
          now: now,
        ).isCorrect,
        isNull,
      );
      expect(
        gradeQuestion(
          type: 'subjective',
          stem: stem,
          userAnswer: '任意作答',
          selfJudged: true,
          now: now,
        ).isCorrect,
        isTrue,
      );
      expect(
        gradeQuestion(
          type: 'subjective',
          stem: stem,
          userAnswer: '任意作答',
          selfJudged: false,
          now: now,
        ).isCorrect,
        isFalse,
      );
    });

    test('A8 rubric：required 全中 + 命中率≥0.8 判对，漏 required 判错', () {
      final AnswerSpec spec = _rubricSpec();
      expect(spec.rubric!.passRatio, kDefaultPassRatio);

      final GradeResult full = gradeQuestion(
        type: 'short_answer',
        stem: '简答',
        userAnswer: '甲、乙、丙、丁、戊（外加一段无关内容）',
        spec: spec,
        now: now,
      );
      expect(full.isCorrect, isTrue);
      expect(full.hit, 5);
      expect(full.total, 5);
      expect(full.isAuto, isTrue);

      // 4/5 = 0.8 恰好达阈值，但 required 的「甲」没写 → 判错。
      final GradeResult missingRequired = gradeQuestion(
        type: 'short_answer',
        stem: '简答',
        userAnswer: '乙、丙、丁、戊',
        spec: spec,
        now: now,
      );
      expect(missingRequired.hit, 4);
      expect(missingRequired.isCorrect, isFalse);
      expect(
        missingRequired.meta.points
            .where((PointGrade p) => p.hit)
            .map((PointGrade p) => p.key)
            .toList(),
        <String>['o-乙', 'o-丙', 'o-丁', 'o-戊'],
      );

      // required 命中、漏 1 个 optional：4/5 仍判对。
      final GradeResult oneOptionalMissing = gradeQuestion(
        type: 'short_answer',
        stem: '简答',
        userAnswer: '甲、乙、丙、丁',
        spec: spec,
        now: now,
      );
      expect(oneOptionalMissing.isCorrect, isTrue);
      expect(oneOptionalMissing.hit, 4);

      // 命中率不足（2/5）判错。
      final GradeResult lowRatio = gradeQuestion(
        type: 'short_answer',
        stem: '简答',
        userAnswer: '甲、乙',
        spec: spec,
        now: now,
      );
      expect(lowRatio.isCorrect, isFalse);
    });

    test('A9 未审核 spec（review_status=pending）一律回退自评', () {
      final AnswerSpec pending = parseAnswerSpec(<String, Object?>{
        ..._rubricSpec().toJson(),
        'review_status': 'pending',
      })!;
      expect(pending.approved, isFalse);

      GradeResult judge({bool? selfJudged}) => gradeQuestion(
        type: 'short_answer',
        stem: '简答',
        userAnswer: '甲、乙、丙、丁、戊',
        spec: pending,
        selfJudged: selfJudged,
        now: now,
      );

      expect(judge().isCorrect, isNull);
      expect(judge(selfJudged: true).isCorrect, isTrue);
      expect(judge(selfJudged: false).isCorrect, isFalse);
      expect(judge().meta.gradedBy, 'manual');
      expect(judge().meta.specFingerprint, pending.fingerprint);
    });
  });

  // ── B. 人工改判 + 快照 ────────────────────────────────────────────────────
  group('B 人工改判与 grade_meta 快照', () {
    test('B10 applyManualHits 写 graded_by=manual 且 toJson/parse 往返一致', () {
      final GradeResult base = gradeQuestion(
        type: 'choice',
        stem: '单选',
        answer: 'A',
        userAnswer: 'B',
        now: now,
      );
      expect(base.isCorrect, isFalse);

      final GradeResult manual = applyManualHits(
        base: base,
        type: 'choice',
        blankHits: <bool>[true],
        now: now,
      );
      expect(manual.meta.gradedBy, 'manual');
      expect(manual.isManual, isTrue);
      expect(manual.isAuto, isFalse);
      expect(manual.isCorrect, isTrue);
      expect(manual.hit, 1);
      expect(manual.total, 1);
      expect(manual.meta.specFingerprint, base.meta.specFingerprint);

      final Map<String, Object?> json = manual.meta.toJson();
      expect(json['graded_by'], 'manual');
      expect(json['graded_at'], now.toIso8601String());
      final GradeMeta? roundTrip = parseGradeMeta(jsonEncode(json));
      expect(roundTrip, isNotNull);
      expect(roundTrip!.gradedBy, 'manual');
      expect(roundTrip.gradedAt, manual.meta.gradedAt);
      expect(roundTrip.specFingerprint, manual.meta.specFingerprint);
      expect(roundTrip.blanks, hasLength(1));
      expect(roundTrip.blanks.single.hit, isTrue);
      expect(roundTrip.blanks.single.expected, 'A');
      expect(roundTrip.blanks.single.actual, 'B');
    });

    test('B10b 简答人工改判按 pointHits 重算 required + 阈值', () {
      final AnswerSpec spec = _rubricSpec();
      final GradeResult base = gradeQuestion(
        type: 'short_answer',
        stem: '简答',
        userAnswer: '乙、丙',
        spec: spec,
        now: now,
      );
      expect(base.meta.points, hasLength(5));
      expect(base.isCorrect, isFalse);

      final GradeResult manual = applyManualHits(
        base: base,
        type: 'short_answer',
        spec: spec,
        pointHits: <bool>[true, true, true, true, false],
        now: now,
      );
      expect(manual.meta.gradedBy, 'manual');
      expect(manual.hit, 4);
      expect(manual.total, 5);
      expect(manual.isCorrect, isTrue);
      expect(manual.meta.specFingerprint, spec.fingerprint);

      // required 没命中 → 人工改判后仍判错。
      final GradeResult stillWrong = applyManualHits(
        base: base,
        type: 'short_answer',
        spec: spec,
        pointHits: <bool>[false, true, true, true, true],
        now: now,
      );
      expect(stillWrong.isCorrect, isFalse);
      expect(stillWrong.hit, 4);
    });

    test('B11 快照不漂移：改 spec 后 restoreVerdict 读同一 raw 不变', () {
      final AnswerSpec specV1 = parseAnswerSpec(<String, Object?>{
        'answer_mode': 'objective',
        'review_status': 'approved',
        'blanks': <Map<String, Object?>>[
          <String, Object?>{'canonical': '甲'},
          <String, Object?>{'canonical': '乙'},
          <String, Object?>{'canonical': '丙'},
        ],
      })!;
      final GradeResult graded = gradeQuestion(
        type: 'fill',
        stem: _stem3,
        answer: '甲|乙|丙',
        userAnswer: '甲|乙|丙',
        spec: specV1,
        now: now,
      );
      final String raw = jsonEncode(graded.meta.toJson());

      final RestoredVerdict before = restoreVerdict(raw);
      final AnswerSpec specV2 = parseAnswerSpec(<String, Object?>{
        'answer_mode': 'objective',
        'review_status': 'approved',
        'blanks': <Map<String, Object?>>[
          <String, Object?>{'canonical': '完全不同的答案'},
        ],
      })!;
      expect(specV2.fingerprint, isNot(specV1.fingerprint));

      final RestoredVerdict after = restoreVerdict(raw);
      expect(after.meta, isNotNull);
      expect(after.meta!.specFingerprint, before.meta!.specFingerprint);
      expect(after.meta!.gradedAt, before.meta!.gradedAt);
      expect(
        after.meta!.blanks.map((BlankGrade b) => b.hit).toList(),
        before.meta!.blanks.map((BlankGrade b) => b.hit).toList(),
      );
      expect(after.display, before.display);
      expect(after.display, '3/3 命中');

      // 源码里 restoreVerdict 只恢复 grade_meta 快照与文案；isCorrect 由调用方
      // 从 attempts.is_correct 水合，因此恒为 null（与任务描述的字面表述不同）。
      expect(before.isCorrect, isNull);
      expect(after.isCorrect, before.isCorrect);
    });
  });

  // ── C. DAO / schema（FFI 真库） ───────────────────────────────────────────
  group('C schema 与 DAO', () {
    test('C12a v9 库含 answer_spec / grade_meta 列，JSON 串读写往返', () async {
      final Database db = await openDb();
      expect(kLocalSchemaVersion, 9);

      final List<Map<String, Object?>> qCols = await db.rawQuery(
        'PRAGMA table_info(questions)',
      );
      final List<Map<String, Object?>> aCols = await db.rawQuery(
        'PRAGMA table_info(attempts)',
      );
      expect(
        qCols.map((Map<String, Object?> c) => c['name']).toList(),
        contains('answer_spec'),
      );
      expect(
        aCols.map((Map<String, Object?> c) => c['name']).toList(),
        contains('grade_meta'),
      );

      final Map<String, Object?> specJson = _rubricSpec().toJson();
      await seedQuestion(
        db,
        'q-spec',
        userId: 'u-1',
        answerSpec: jsonEncode(specJson),
      );
      final Map<String, Object?> qRow = (await db.query(
        'questions',
        where: 'local_id = ?',
        whereArgs: <Object?>['q-spec'],
      )).single;
      expect(
        parseAnswerSpec(qRow['answer_spec'])!.rubric!.points,
        hasLength(5),
      );

      final GradeMeta meta = GradeMeta(
        gradedBy: 'manual',
        blanks: <BlankGrade>[BlankGrade(hit: true, expected: 'A', actual: 'A')],
        specFingerprint: 'deadbeef',
        gradedAt: _ts,
      );
      await seedAttempt(
        db,
        'a-spec',
        userId: 'u-1',
        questionId: 'q-spec',
        isCorrect: true,
        gradeMeta: jsonEncode(meta.toJson()),
      );
      final Map<String, Object?> aRow = (await db.query(
        'attempts',
        where: 'local_id = ?',
        whereArgs: <Object?>['a-spec'],
      )).single;
      final GradeMeta? restored = parseGradeMeta(aRow['grade_meta']);
      expect(restored, isNotNull);
      expect(restored!.gradedBy, 'manual');
      expect(restored.specFingerprint, 'deadbeef');
      expect(restored.blanks.single.hit, isTrue);
      expect(restoreVerdict(aRow['grade_meta']).display, '1/1 命中（人工）');
    });

    test('C12b v8→v9 仅加列不清数据：原有 questions/attempts 行保留', () async {
      // 用当前建库脚本去掉两列，手工造一个真正的 v8 库；索引/其它列保持原样，
      // 这样 onUpgrade 的 from<9 分支走 ALTER TABLE，而 from<8 的 DELETE 不触发。
      final List<String> v8Statements = kLocalSchemaStatements
          .map(
            (String s) => s
                .replaceAll(RegExp(r'\n\s*answer_spec\s+TEXT,'), '')
                .replaceAll(RegExp(r'\n\s*grade_meta\s+TEXT,'), ''),
          )
          .toList(growable: false);

      final Database v8 = await databaseFactoryFfi.openDatabase(
        dbPath,
        options: OpenDatabaseOptions(
          version: 8,
          onCreate: (Database db, int version) async {
            final Batch batch = db.batch();
            for (final String statement in v8Statements) {
              batch.execute(statement);
            }
            await batch.commit(noResult: true);
          },
        ),
      );
      try {
        final List<Map<String, Object?>> v8QCols = await v8.rawQuery(
          'PRAGMA table_info(questions)',
        );
        final List<Map<String, Object?>> v8ACols = await v8.rawQuery(
          'PRAGMA table_info(attempts)',
        );
        expect(
          v8QCols.map((Map<String, Object?> c) => c['name']).toList(),
          isNot(contains('answer_spec')),
        );
        expect(
          v8ACols.map((Map<String, Object?> c) => c['name']).toList(),
          isNot(contains('grade_meta')),
        );

        final LocalQuestion legacy = LocalQuestion(
          localId: 'q-v8',
          userId: 'u-v8',
          type: 'choice',
          stem: '升级前题干',
          answer: 'A',
          contentHash: 'hash-q-v8',
          createdAt: _ts,
          updatedAt: _ts,
        );
        await v8.insert('questions', legacy.toRow()..remove('answer_spec'));
        await v8.insert('attempts', <String, Object?>{
          Col.localId: 'a-v8',
          Col.serverId: null,
          Col.syncState: SyncState.synced,
          'question_id': 'q-v8',
          'user_id': 'u-v8',
          'session_id': 's-v8',
          'is_correct': 1,
          'answer_text': 'A',
          Col.createdAt: _ts,
          Col.updatedAt: _ts,
          Col.version: 1,
        });
      } finally {
        await v8.close();
      }

      // 由 LocalDb 以 v9 打开 → 触发 onUpgrade(8 → 9)。
      final Database db = await openDb();
      expect(
        (await db.rawQuery('PRAGMA table_info(questions)'))
            .map((Map<String, Object?> c) => c['name'])
            .toList(),
        contains('answer_spec'),
      );
      expect(
        (await db.rawQuery('PRAGMA table_info(attempts)'))
            .map((Map<String, Object?> c) => c['name'])
            .toList(),
        contains('grade_meta'),
      );

      final List<Map<String, Object?>> questions = await db.query('questions');
      expect(questions, hasLength(1));
      expect(questions.single[Col.localId], 'q-v8');
      expect(questions.single['answer'], 'A');
      expect(questions.single['answer_spec'], isNull);

      final List<Map<String, Object?>> attempts = await db.query('attempts');
      expect(attempts, hasLength(1));
      expect(attempts.single[Col.localId], 'a-v8');
      expect(attempts.single['grade_meta'], isNull);

      // 新列可写：写 JSON 串再读回一致。
      final String encoded = jsonEncode(_rubricSpec().toJson());
      await db.update(
        'questions',
        <String, Object?>{'answer_spec': encoded},
        where: 'local_id = ?',
        whereArgs: <Object?>['q-v8'],
      );
      final Map<String, Object?> after = (await db.query(
        'questions',
        where: 'local_id = ?',
        whereArgs: <Object?>['q-v8'],
      )).single;
      expect(after['answer_spec'], encoded);
      expect(
        parseAnswerSpec(after['answer_spec'])!.rubric!.points,
        hasLength(5),
      );
    });

    test('C13 空答案题排除 + requireAnswer/hasAnswer 过滤', () async {
      final Database db = await openDb();
      const String uid = 'u-1';
      await seedQuestion(
        db,
        'q-empty',
        userId: uid,
        answer: '',
        createdAt: '2026-12-18T01:00:00.000Z',
      );
      await seedQuestion(
        db,
        'q-ok',
        userId: uid,
        answer: '有答案',
        createdAt: '2026-12-18T02:00:00.000Z',
      );

      const QuestionDao dao = QuestionDao();
      final List<LocalQuestion> practice = await dao.listForPractice(
        db,
        userId: uid,
        source: LocalQuestionSource.mine,
        requireAnswer: true,
      );
      expect(practice.map((LocalQuestion q) => q.localId).toList(), <String>[
        'q-ok',
      ]);

      final List<LocalQuestion> noAnswer = await dao.listForManage(
        db,
        uid,
        hasAnswer: false,
      );
      expect(noAnswer.map((LocalQuestion q) => q.localId).toList(), <String>[
        'q-empty',
      ]);

      final List<LocalQuestion> hasAnswer = await dao.listForManage(
        db,
        uid,
        hasAnswer: true,
      );
      expect(hasAnswer.map((LocalQuestion q) => q.localId).toList(), <String>[
        'q-ok',
      ]);

      // 未开启 requireAnswer 时两题都抽得到，且 countForPractice 口径一致。
      final int allCount = await dao.countForPractice(
        db,
        userId: uid,
        source: LocalQuestionSource.mine,
      );
      final int answerCount = await dao.countForPractice(
        db,
        userId: uid,
        source: LocalQuestionSource.mine,
        requireAnswer: true,
      );
      expect(allCount, 2);
      expect(answerCount, 1);
      final List<LocalQuestion> all = await dao.listForPractice(
        db,
        userId: uid,
        source: LocalQuestionSource.mine,
      );
      expect(
        all.map((LocalQuestion q) => q.localId).toList(),
        containsAll(<String>['q-empty', 'q-ok']),
      );
    });

    test('C14 AttemptsDao 改判落地 is_correct 与 grade_meta 快照', () async {
      final Database db = await openDb();
      await seedQuestion(db, 'q-1', userId: 'u-1', answer: 'A');
      await seedAttempt(
        db,
        'a-1',
        userId: 'u-1',
        questionId: 'q-1',
        answerText: 'B',
        isCorrect: false,
      );

      const AttemptsDao attemptsDao = AttemptsDao();
      final String? localId = await attemptsDao.findAttemptLocalId(
        db,
        's-1',
        'q-1',
        answerText: 'B',
      );
      expect(localId, 'a-1');
      expect(
        await attemptsDao.findAttemptLocalId(db, 's-1', 'q-1', answerText: 'A'),
        isNull,
      );

      final GradeMeta meta = GradeMeta(
        gradedBy: 'manual',
        blanks: <BlankGrade>[BlankGrade(hit: true, expected: 'A', actual: 'B')],
        gradedAt: _ts,
      );
      expect(
        await attemptsDao.updateVerdict(
          db,
          localId!,
          isCorrect: true,
          gradeMeta: meta.toJson(),
        ),
        1,
      );

      final Map<String, Object?> row = (await db.query(
        'attempts',
        where: 'local_id = ?',
        whereArgs: <Object?>['a-1'],
      )).single;
      expect(row['is_correct'], 1);
      final GradeMeta? restored = parseGradeMeta(row['grade_meta']);
      expect(restored, isNotNull);
      expect(restored!.gradedBy, 'manual');
      expect(restored.blanks.single.expected, 'A');
      expect(restored.blanks.single.actual, 'B');
      expect(restoreVerdict(row['grade_meta']).display, '1/1 命中（人工）');
    });
  });
}
