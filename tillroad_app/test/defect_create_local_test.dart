// 阶段3补丁：缺陷单创建/归因全本地化补漏回归。
//
// Bug1：练习结果页「去归因」点进建单 —— 本地题（只有 local_id、无 server_id）
//   不再被「这道题还只在本机…」拦截；practice_result_page.dart 已删拦截，
//   这里断言源码中不再含拦截文案（防止回潮）。
// Bug2：新建缺陷单选科目后考点列表正确显示（含此前新建考点）。
//   数据层：loadSubjectsWithNodeCounts 返回每门科目 + 考点数；
//   loadKnowledgeNodes 按 subjects.local_id 口径加载，能读到新建考点；
//   pickDefectDefaultSubjectId 默认选择逻辑（入口科目有效→沿用；
//   否则退到第一门有考点科目；再否则第一门）。
//   提交：WriteQueue.enqueueCreateDefect 真实落库，question_id 用 local_id 不报错。

import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:tillroad_app/config/api_config.dart';
import 'package:tillroad_app/config/local_config.dart' show kLocalDbReady;
import 'package:tillroad_app/local/dao/dao_base.dart';
import 'package:tillroad_app/local/dao/table_daos.dart';
import 'package:tillroad_app/local/local_db.dart';
import 'package:tillroad_app/local/local_queries.dart'
    show
        loadKnowledgeNodes,
        loadSubjectsWithNodeCounts,
        pickDefectDefaultSubjectId;
import 'package:tillroad_app/local/write_queue.dart'
    show WriteQueue, WriteQueueResult;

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
    tempDir = await Directory.systemTemp.createTemp('tillroad_defect_create_');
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

  Future<void> seedProfile(String localId) async {
    await LocalDaos.examProfiles.insert(db, <String, Object?>{
      Col.localId: localId,
      Col.serverId: null,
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
    String profileId, {
    String? serverId,
    String? name,
  }) async {
    await LocalDaos.subjects.insert(db, <String, Object?>{
      Col.localId: localId,
      Col.serverId: serverId,
      Col.syncState: SyncState.synced,
      'exam_profile_id': profileId,
      'name': name ?? '科目 $localId',
      'created_at': _oldTime,
      'updated_at': _oldTime,
      'version': 1,
    });
  }

  Future<void> seedNode(
    String localId,
    String subjectLocalId, {
    String? serverId,
    String? title,
  }) async {
    await LocalDaos.knowledgeNodes.insert(db, <String, Object?>{
      Col.localId: localId,
      Col.serverId: serverId,
      Col.syncState: SyncState.synced,
      'subject_id': subjectLocalId,
      'title': title ?? '考点 $localId',
      'created_at': _oldTime,
      'updated_at': _oldTime,
      'version': 1,
    });
  }

  group('Bug2 数据层：科目 + 考点数', () {
    test('loadSubjectsWithNodeCounts 返回本档案下全部科目及各自考点数', () async {
      await seedProfile('ep-1');
      await seedSubject('sub-empty', 'ep-1', name: '未分类');
      await seedSubject('sub-with', 'ep-1', name: '行测');
      await seedNode('n1', 'sub-with', title: '言语理解');
      await seedNode('n2', 'sub-with', title: '数量关系');
      await seedNode('n3', 'sub-with', title: '资料分析');
      // 另一档案的科目+考点不应混进来。
      await seedProfile('ep-2');
      await seedSubject('sub-other', 'ep-2');
      await seedNode('n-other', 'sub-other');

      final List<Map<String, Object?>> rows = await loadSubjectsWithNodeCounts(
        'ep-1',
      );

      expect(rows.length, 2, reason: '只返回本档案 ep-1 的两门科目');
      final Map<String, int> counts = <String, int>{
        for (final Map<String, Object?> r in rows)
          '${r['id']}': (r['node_count'] as int?) ?? 0,
      };
      expect(counts['sub-empty'], 0, reason: '未分类科目 0 个考点');
      expect(counts['sub-with'], 3, reason: '行测科目 3 个新建考点');
      expect(counts.containsKey('sub-other'), isFalse);
    });

    test('loadSubjectsWithNodeCounts 按 wire id（server_id）传入也能解析到档案', () async {
      await seedProfile('ep-local');
      // profile 存 server_id = ep-wire，科目外键指向 server_id（历史口径）。
      await db.update(
        'exam_profiles',
        <String, Object?>{Col.serverId: 'ep-wire'},
        where: '${Col.localId} = ?',
        whereArgs: <Object?>['ep-local'],
      );
      await seedSubject('sub-a', 'ep-wire');
      await seedNode('n-a', 'sub-a');

      final List<Map<String, Object?>> rows = await loadSubjectsWithNodeCounts(
        'ep-wire',
      );

      expect(rows.length, 1);
      expect(rows.first['id'], 'sub-a');
      expect(rows.first['node_count'], 1);
    });
  });

  group('Bug2 数据层：默认科目选择', () {
    final List<Map<String, Object?>> subjects = <Map<String, Object?>>[
      <String, Object?>{'id': 'sub-empty', 'name': '未分类', 'node_count': 0},
      <String, Object?>{'id': 'sub-with', 'name': '行测', 'node_count': 3},
      <String, Object?>{'id': 'sub-third', 'name': '公基', 'node_count': 1},
    ];

    test('入口传入的科目有效就沿用', () {
      expect(
        pickDefectDefaultSubjectId(subjects, 'sub-empty'),
        'sub-empty',
        reason: '保留入口科目，尊重调用方上下文',
      );
    });

    test('入口科目无效时退到第一门有考点的科目', () {
      expect(
        pickDefectDefaultSubjectId(subjects, 'not-in-profile'),
        'sub-with',
        reason: '跳过 0 考点的未分类，选第一门有考点的行测',
      );
    });

    test('全部无考点时退到第一门；空列表返回 null', () {
      final List<Map<String, Object?>> allEmpty = <Map<String, Object?>>[
        <String, Object?>{'id': 'a', 'node_count': 0},
        <String, Object?>{'id': 'b', 'node_count': 0},
      ];
      expect(pickDefectDefaultSubjectId(allEmpty, 'zzz'), 'a');
      expect(pickDefectDefaultSubjectId(<Map<String, Object?>>[], 'a'), isNull);
    });
  });

  group('Bug2 数据层：考点按 local_id 口径加载（含新建考点）', () {
    test('loadKnowledgeNodes 能读到此前新建的考点，parent_id 为 local_id', () async {
      await seedProfile('ep-1');
      await seedSubject('sub-with', 'ep-1', name: '党建');
      // 父考点 + 子考点（模拟阶段2b-1 新建考点同步写本地的口径）。
      await seedNode('parent-local', 'sub-with', title: '党建知识');
      // 单独插入带 parent 的子考点。
      await LocalDaos.knowledgeNodes.insert(db, <String, Object?>{
        Col.localId: 'child-local',
        Col.serverId: null,
        Col.syncState: SyncState.synced,
        'subject_id': 'sub-with',
        'parent_id': 'parent-local',
        'title': '性质宗旨理想',
        'created_at': _oldTime,
        'updated_at': _oldTime,
        'version': 1,
      });

      final List<Map<String, Object?>> nodes = await loadKnowledgeNodes(
        'sub-with',
      );

      expect(nodes.length, 2, reason: '两门新建考点都应可见');
      final Set<String> ids = nodes
          .map((Map<String, Object?> n) => '${n['id']}')
          .toSet();
      expect(ids, contains('parent-local'));
      expect(ids, contains('child-local'));
      final Map<String, Object?> child = nodes.firstWhere(
        (Map<String, Object?> n) => n['id'] == 'child-local',
      );
      expect(child['parent_id'], 'parent-local');
    });
  });
  group('Bug1 源码断言：去归因不再拦截本地题', () {
    test('practice_result_page.dart 不再含本地题拦截文案', () {
      final File f = File('lib/pages/practice_result_page.dart');
      expect(f.existsSync(), isTrue, reason: '测试须在 app 包根目录运行');
      final String src = f.readAsStringSync();
      expect(src.contains('还只在本机'), isFalse);
      expect(src.contains('需要云端题目id'), isFalse);
      expect(src.contains('_isLocalOnly'), isFalse);
    });
  });

  group('Bug1 + 提交：练习关联题去归因本地题照常建单', () {
    test('去归因本地题（仅 local_id）enqueueCreateDefect 成功且列表可见', () async {
      await seedProfile('ep-1');
      await seedSubject('sub-with', 'ep-1');
      await seedNode('n1', 'sub-with');

      // 题干本地题，只有 local_id，无 server_id（离线导入场景）。
      await LocalDaos.questions.insert(db, <String, Object?>{
        Col.localId: 'question-local-1',
        Col.serverId: null,
        Col.syncState: SyncState.synced,
        'user_id': kDemoUserId,
        'subject_id': 'sub-with',
        'knowledge_node_id': 'n1',
        'type': 'single_choice',
        'stem': '连本地题也能归因',
        'options': '[]',
        'answer': 'A',
        'content_hash': 'hash-question-local-1',
        'created_at': _oldTime,
        'updated_at': _oldTime,
        'version': 1,
      });

      final WriteQueueResult result = await WriteQueue.enqueueCreateDefect(
        userId: kDemoUserId,
        examProfileId: 'ep-1',
        qType: 'single_choice',
        errorCause: '练习中未掌握',
        errorLayer: '识别',
        knowledgeNodeId: 'n1',
        questionId: 'question-local-1',
        questionLocalId: 'question-local-1',
      );

      expect(result.ticketLocalId, isNotEmpty);

      final List<Map<String, Object?>> rows = await db.query(
        'defect_tickets',
        where: '${Col.localId} = ?',
        whereArgs: <Object?>[result.ticketLocalId],
      );
      expect(rows.length, 1);
      expect(rows.first['question_id'], 'question-local-1');
      expect(rows.first['question_local_id'], 'question-local-1');
      expect(rows.first['knowledge_node_id'], 'n1');
      expect(rows.first['error_cause'], '练习中未掌握');
    });
  });
}
