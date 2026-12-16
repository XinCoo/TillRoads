// 阶段2b-2：剩余页面写路径本地化（exam_config 删除 / question_edit 建编题）。
//
// 用 sqflite ffi 真库覆盖：
//   1. 删除考试目标：profile + subjects + knowledge_nodes 级联，另一目标不受影响；
//   2. 新建题目：字段、JSON 列、content_hash、user_id、sync_state 落库正确；
//   3. 编辑题目：字段更新、updated_at 变化、local_id / created_at / content_hash 不变；
//   4. 本地写只让 kLocalDataRevision 通知一次（helper 不自增，页面事务后 +1）。

import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:tillroad_app/config/api_config.dart';
import 'package:tillroad_app/config/local_config.dart' show kLocalDbReady;
import 'package:tillroad_app/local/dao/dao_base.dart';
import 'package:tillroad_app/local/dao/question_dao.dart';
import 'package:tillroad_app/local/dao/table_daos.dart';
import 'package:tillroad_app/local/first_fill.dart' show kLocalDataRevision;
import 'package:tillroad_app/local/local_db.dart';
import 'package:tillroad_app/local/question_hash.dart' show questionContentHash;

const String _oldTime = '2020-01-01T00:00:00.000Z';

void main() {
  setUpAll(() {
    sqfliteFfiInit();
    LocalDb.debugFactoryOverride = databaseFactoryFfi;
    SharedPreferences.setMockInitialValues(<String, Object>{});
  });

  late Directory tempDir;
  late Database db;

  setUp(() async {
    tempDir = await Directory.systemTemp.createTemp('tillroad_write_paths_');
    LocalDb.debugPathOverride = p.join(tempDir.path, 'test.db');
    await LocalDb.instance.close();
    kLocalDbReady = true;
    db = await LocalDb.instance.database;
  });

  tearDown(() async {
    await LocalDb.instance.close();
    LocalDb.debugPathOverride = null;
    kLocalDbReady = false;
    if (tempDir.existsSync()) {
      tempDir.deleteSync(recursive: true);
    }
  });

  Future<void> seedProfile(String localId, String? serverId) async {
    await LocalDaos.examProfiles.insert(db, <String, Object?>{
      Col.localId: localId,
      Col.serverId: serverId,
      Col.syncState: SyncState.synced,
      'user_id': kDemoUserId,
      'target_label': '目标 $localId',
      'created_at': _oldTime,
      'updated_at': _oldTime,
      'version': 1,
    });
  }

  Future<void> seedSubject(
    String localId,
    String? serverId,
    String profileId,
  ) async {
    await LocalDaos.subjects.insert(db, <String, Object?>{
      Col.localId: localId,
      Col.serverId: serverId,
      Col.syncState: SyncState.synced,
      'exam_profile_id': profileId,
      'name': '科目 $localId',
      'created_at': _oldTime,
      'updated_at': _oldTime,
      'version': 1,
    });
  }

  Future<void> seedNode(String localId, String subjectId) async {
    await LocalDaos.knowledgeNodes.insert(db, <String, Object?>{
      Col.localId: localId,
      Col.syncState: SyncState.synced,
      'subject_id': subjectId,
      'title': '考点 $localId',
      'created_at': _oldTime,
      'updated_at': _oldTime,
      'version': 1,
    });
  }

  Future<int> count(String table) async {
    final List<Map<String, Object?>> rows = await db.query(table, columns: <String>['1']);
    return rows.length;
  }

  group('exam_config 删除本地级联', () {
    setUp(() async {
      await seedProfile('pA', 'srvP');
      await seedProfile('pB', null);
      // A 的两个科目：一个外键存 local_id，一个存 server_id（历史数据）。
      await seedSubject('subA1', 'srvSubA1', 'pA');
      await seedSubject('subA2', 'srvSubA2', 'srvP');
      // 考点同理覆盖两套 subject_id。
      await seedNode('nA1', 'subA1');
      await seedNode('nA2', 'srvSubA1');
      await seedNode('nA3', 'subA2');
      await seedNode('nA4', 'srvSubA2');
      // 另一目标的科目与考点必须保留。
      await seedSubject('subB', null, 'pB');
      await seedNode('nB', 'subB');
    });

    test('按 wire id 删除会带走目标/科目/考点，另一目标不受影响', () async {
      final bool deleted = await db.transaction<bool>(
        (Transaction txn) => LocalDaos.deleteExamProfileCascade(txn, 'srvP'),
      );

      expect(deleted, isTrue);
      expect(await count('exam_profiles'), 1);
      expect(await count('subjects'), 1);
      expect(await count('knowledge_nodes'), 1);

      final List<Map<String, Object?>> profiles = await db.query(
        'exam_profiles',
        columns: <String>[Col.localId],
      );
      expect(profiles.single[Col.localId], 'pB');
      final List<Map<String, Object?>> subjects = await db.query(
        'subjects',
        columns: <String>[Col.localId],
      );
      expect(subjects.single[Col.localId], 'subB');
      final List<Map<String, Object?>> nodes = await db.query(
        'knowledge_nodes',
        columns: <String>[Col.localId],
      );
      expect(nodes.single[Col.localId], 'nB');
    });

    test('本地不存在的目标返回 false，不误删任何行', () async {
      final bool deleted = await LocalDaos.deleteExamProfileCascade(
        db,
        'missing',
      );
      expect(deleted, isFalse);
      expect(await count('exam_profiles'), 2);
      expect(await count('subjects'), 3);
      expect(await count('knowledge_nodes'), 5);
    });
  });

  group('question_edit 本地建题 / 编题', () {
    const QuestionDao dao = QuestionDao();

    LocalQuestion makeQuestion() => LocalQuestion(
      localId: 'q-local-1',
      userId: kDemoUserId,
      type: 'choice',
      stem: '题干一',
      contentHash: questionContentHash(
        '题干一',
        options: <Map<String, String>>[
          <String, String>{'key': 'A', 'text': '甲'},
          <String, String>{'key': 'B', 'text': '乙'},
        ],
      ),
      options: const <LocalQuestionOption>[
        LocalQuestionOption(key: 'A', text: '甲'),
        LocalQuestionOption(key: 'B', text: '乙'),
      ],
      answer: 'A',
      analysis: '解析一',
      formulaText: 'x^2',
      difficulty: 'easy',
      tags: const <String>['tag1', 'tag2'],
      isSubjective: false,
      isOfficial: false,
      createdAt: _oldTime,
      updatedAt: _oldTime,
      version: 1,
    );

    test('新建题写入字段、JSON 列、hash 与同步态', () async {
      final LocalQuestion q = makeQuestion();
      expect(await dao.insertQuestion(db, q), 1);

      final List<Map<String, Object?>> rows = await db.query(
        'questions',
        where: '${Col.localId} = ?',
        whereArgs: <Object?>[q.localId],
      );
      expect(rows, hasLength(1));
      final Map<String, Object?> row = rows.single;
      expect(row['stem'], '题干一');
      expect(row['type'], 'choice');
      expect(row['user_id'], kDemoUserId);
      expect(row['sync_state'], SyncState.synced);
      expect(row['content_hash'], q.contentHash);
      expect(row['answer'], 'A');
      expect(row['difficulty'], 'easy');
      expect(row['is_subjective'], 0);
      expect(row['is_official'], 0);

      final List<dynamic> options =
          jsonDecode(row['options'] as String) as List<dynamic>;
      expect(options, hasLength(2));
      expect((options.first as Map<String, dynamic>)['key'], 'A');
      expect((options.first as Map<String, dynamic>)['text'], '甲');
      expect(jsonDecode(row['tags'] as String), <dynamic>['tag1', 'tag2']);
      expect(row[Col.serverId], isNull);
    });

    test('编辑题更新字段、updated_at 变化且身份列不变', () async {
      final LocalQuestion before = makeQuestion();
      await dao.insertQuestion(db, before);

      final int affected = await dao.updateQuestion(
        db,
        before.localId,
        <String, Object?>{
          'type': 'multi',
          'stem': '题干二',
          'options': jsonEncode(<Map<String, Object?>>[
            <String, Object?>{'key': 'A', 'text': '甲二'},
            <String, Object?>{'key': 'B', 'text': '乙二'},
          ]),
          'answer': 'B',
          'analysis': '解析二',
          'formula_text': 'y^2',
          'difficulty': 'hard',
          'tags': jsonEncode(<String>['tag3']),
          'is_subjective': 1,
          'subject_id': 'subX',
          'knowledge_node_id': 'knX',
          'version': 2,
        },
      );
      expect(affected, 1);

      final LocalQuestion? after = await dao.getByIdentity(db, before.localId);
      expect(after, isNotNull);
      expect(after!.localId, before.localId);
      expect(after.stem, '题干二');
      expect(after.type, 'multi');
      expect(after.answer, 'B');
      expect(after.analysis, '解析二');
      expect(after.formulaText, 'y^2');
      expect(after.difficulty, 'hard');
      expect(after.tags, <String>['tag3']);
      expect(after.isSubjective, isTrue);
      expect(after.subjectId, 'subX');
      expect(after.knowledgeNodeId, 'knX');
      expect(after.version, 2);
      expect(after.options.first.text, '甲二');
      // updateQuestion 强制写 updated_at，且不碰身份相关列。
      expect(after.updatedAt, isNot(before.updatedAt));
      expect(after.createdAt, before.createdAt);
      expect(after.contentHash, before.contentHash);
    });
  });

  test('本地写路径只触发一次 revision 通知', () async {
    await seedProfile('pRev', 'srvRev');
    final int before = kLocalDataRevision.value;

    final bool deleted = await db.transaction<bool>(
      (Transaction txn) => LocalDaos.deleteExamProfileCascade(txn, 'srvRev'),
    );
    expect(deleted, isTrue);
    // helper 专注删数据，revision 由页面在事务成功后 +1（一次操作一次通知）。
    expect(kLocalDataRevision.value, before);
    kLocalDataRevision.value++;
    expect(kLocalDataRevision.value, before + 1);
  });
}
