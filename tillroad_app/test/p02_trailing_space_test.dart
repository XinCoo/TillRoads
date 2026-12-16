// 任务 P0.2 回归：用「真实触发输入」验证键名归一化 + 空名兜底 + 考点连带。
//
// 为什么要单造 fixture：上一轮 questions.json / sample-04 的键名与值都干净，
// 没打到病灶。真实题库里键名和字符串值都带尾随空格（"subject "/"stem "/
// "node "/"type "），套题的 subject 甚至是纯空格 " "。这里把这种输入内联进来，
// 走完整 importQuestionsLocally 生产路径，断言落库结果而不是中间解析量。
//
// ★ 尾随空格是病灶本身：下面两个 Map 里键与值末尾的空格必须原样保留，
//   任何格式化器都不要动它们——jsonEncode 会如实把它们写进 JSON。
//   T1 若键名没归一化，stem 会被判空、题目进 failed，落库行数就是 0。

import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart' show debugPrint;
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:tillroad_app/config/api_config.dart';
import 'package:tillroad_app/config/local_config.dart';
import 'package:tillroad_app/local/dao/dao_base.dart';
import 'package:tillroad_app/local/dao/table_daos.dart';
import 'package:tillroad_app/local/local_db.dart';
import 'package:tillroad_app/local/local_import.dart';
import 'package:tillroad_app/logging/app_logger.dart';

void main() {
  setUpAll(() {
    sqfliteFfiInit();
    LocalDb.debugFactoryOverride = databaseFactoryFfi;
  });

  late Directory tempDir;

  setUp(() async {
    tempDir = await Directory.systemTemp.createTemp('p02_tailspace_');
    LocalDb.debugPathOverride = p.join(tempDir.path, 'p02.db');
    await LocalDb.instance.close();
    // importQuestionsLocally 的守卫是启动流程才置的全局标志，纯单测要自己开。
    kLocalDbReady = true;
    AppLogger.instance.resetForTest();
    AppLogger.instance.mirrorToConsole = true;
    AppLogger.instance.clearMemory();
  });

  tearDown(() async {
    await LocalDb.instance.close();
    LocalDb.debugPathOverride = null;
    kLocalDbReady = false;
    if (tempDir.existsSync()) tempDir.deleteSync(recursive: true);
  });

  // ── 真实触发输入 ──────────────────────────────────────────────────────────

  /// 时政型（精确匹配）：subject/node/type/stem/answer/tags 全部带尾随空格。
  Map<String, Object?> shiZhengQuestion() => <String, Object?>{
        'subject ': '时政 ',
        'node ': '时政 ',
        'type ': 'fill ',
        'stem ': '测试题干一 ',
        'options ': <Object?>[],
        'answer ': '答案 ',
        'difficulty ': 'medium ',
        'tags ': <Object?>['时政 '],
      };

  /// 套题型（空名兜底 + 两级考点）：subject 为纯空格，node 两级，
  /// is_subjective / needs_review / review_note 也带尾随空格键名。
  Map<String, Object?> taoTiQuestion() => <String, Object?>{
        'subject ': ' ',
        'node ': '党建知识/性质宗旨理想 ',
        'type ': 'short_answer ',
        'stem ': '党的根本宗旨是什么？ ',
        'options ': <Object?>[],
        'answer ': '全心全意为人民服务。 ',
        'difficulty ': 'medium ',
        'tags ': <Object?>['性质宗旨理想 '],
        'is_subjective ': true,
        'needs_review ': true,
        'review_note ': '缺少科目信息 ',
      };

  List<int> bytesOf(Map<String, Object?> q) =>
      utf8.encode(jsonEncode(<Object?>[q]));

  Future<String> seedProfile() async {
    final dynamic db = await LocalDb.instance.database;
    const String id = 'p02-profile';
    final String now = nowIso();
    await LocalDaos.examProfiles.insert(db, <String, Object?>{
      Col.localId: id,
      Col.serverId: null,
      Col.syncState: SyncState.synced,
      Col.userId: kDemoUserId,
      'target_label': 'P02 目标',
      'status': 'active',
      Col.createdAt: now,
      Col.updatedAt: now,
      Col.version: 1,
    });
    return id;
  }

  Future<String> seedSubject(String profileId, String name,
      {String? localId}) async {
    final dynamic db = await LocalDb.instance.database;
    final String id = localId ?? 'subject-$name';
    final String now = nowIso();
    await LocalDaos.subjects.insert(db, <String, Object?>{
      Col.localId: id,
      Col.serverId: null,
      Col.syncState: SyncState.synced,
      'exam_profile_id': profileId,
      'name': name,
      Col.createdAt: now,
      Col.updatedAt: now,
      Col.version: 1,
    });
    return id;
  }

  Future<List<Map<String, Object?>>> allQuestions() async {
    final dynamic db = await LocalDb.instance.database;
    return db.query('questions', where: 'user_id = ?',
        whereArgs: <Object?>[kDemoUserId]);
  }

  Future<List<Map<String, Object?>>> allNodes() async {
    final dynamic db = await LocalDb.instance.database;
    return db.query('knowledge_nodes');
  }

  String lastImportLog() {
    final List<LogEntry> logs = AppLogger.instance.entries
        .where((LogEntry e) =>
            e.tag == 'IMPORT' && e.message.contains('导入完成'))
        .toList();
    return logs.isEmpty ? '' : logs.last.message;
  }

  // ── T1：键名归一化 ────────────────────────────────────────────────────────

  group('T1 键名归一化（尾随空格病灶）', () {
    test('stem/type/answer 去空格后正确落库，题干不被误判空', () async {
      await seedProfile();
      final ImportLocalResult r = await importQuestionsLocally(
        filename: 'tailspace.json',
        bytes: bytesOf(shiZhengQuestion()),
      );
      expect(r.error, isNull, reason: '导入不该失败：${r.error}');
      expect(r.failed, 0,
          reason: '键名 "stem " 未归一化会把题干判空、题目进 failed');
      expect(r.added, 1);

      final List<Map<String, Object?>> rows = await allQuestions();
      expect(rows.length, 1);
      expect(rows.single['stem'], '测试题干一',
          reason: '值 "测试题干一 " 的尾随空格应被 trim');
      expect(rows.single['type'], 'fill', reason: '"fill " 应映射为 fill');
      expect(rows.single['answer'], '答案');
    });
  });

  // ── T2：时政精确匹配 ──────────────────────────────────────────────────────

  group('T2 时政精确匹配', () {
    test('subject/node 去空格后命中预置科目，考点非空，分布无 null 桶', () async {
      final String profileId = await seedProfile();
      final String sid = await seedSubject(profileId, '时政',
          localId: 'subject-shizheng');
      AppLogger.instance.clearMemory();

      final ImportLocalResult r = await importQuestionsLocally(
        filename: 'tailspace-sz.json',
        bytes: bytesOf(shiZhengQuestion()),
      );
      expect(r.error, isNull);
      expect(r.added, 1);

      final List<Map<String, Object?>> rows = await allQuestions();
      expect(rows.single['subject_id'], sid,
          reason: '"时政 " 去空格后应精确命中预置科目');
      final String? nodeId = rows.single['knowledge_node_id'] as String?;
      expect(nodeId, isNotNull, reason: '考点 "时政 " 应建/复用并挂到题目');

      final Map<String, int> dist =
          summarizeSubjectIdDistribution(r.subjectMatches);
      expect(dist.containsKey('null'), isFalse, reason: '分布不应有 null 桶');
      final String key = sid.length <= 8 ? sid : sid.substring(0, 8);
      expect(dist[key], 1, reason: '分布应按 subject_id 前缀聚合');

      final String log = lastImportLog();
      expect(log, contains('subject_id 分布'));
      expect(log, contains(key));
      debugPrint('[T2-时政] $log');
      debugPrint('[T2-时政] subject_id=$sid knowledge_node_id=$nodeId');
    });
  });

  // ── T3：套题空名兜底 + 两级考点 ──────────────────────────────────────────

  group('T3 套题空名兜底', () {
    test('纯空格 subject 走未分类，两级考点正确，分布无 null 桶', () async {
      await seedProfile(); // 不预置匹配科目，逼出 fallback
      AppLogger.instance.clearMemory();

      final ImportLocalResult r = await importQuestionsLocally(
        filename: 'tailspace-tt.json',
        bytes: bytesOf(taoTiQuestion()),
      );
      expect(r.error, isNull);
      expect(r.added, 1);

      final List<Map<String, Object?>> rows = await allQuestions();
      expect(rows.length, 1);
      final Map<String, Object?> row = rows.single;
      final String? sid = row['subject_id'] as String?;
      expect(sid, isNotNull);
      expect(sid!.isNotEmpty, isTrue,
          reason: '纯空格 subject 应兜底到「未分类」而非落 NULL');
      expect(row['type'], 'short_answer',
          reason: '"short_answer " 应映射为 short_answer');
      expect(row['stem'], '党的根本宗旨是什么？');

      final String? nodeId = row['knowledge_node_id'] as String?;
      expect(nodeId, isNotNull, reason: '题目应挂到末级考点');
      final List<Map<String, Object?>> nodes = await allNodes();
      final Set<Object?> titles =
          nodes.map((Map<String, Object?> n) => n['title']).toSet();
      expect(titles, containsAll(<String>['党建知识', '性质宗旨理想']),
          reason: 'node 按 "/" 拆成两级');
      final Map<String, Object?> parent = nodes.firstWhere(
          (Map<String, Object?> n) => n['title'] == '党建知识');
      final Map<String, Object?> child = nodes.firstWhere(
          (Map<String, Object?> n) => n['title'] == '性质宗旨理想');
      expect(child['parent_id'], parent['local_id'],
          reason: '两级考点应挂成父子');
      expect(nodeId, child['local_id'], reason: '题目应挂到末级考点');

      final Map<String, int> dist =
          summarizeSubjectIdDistribution(r.subjectMatches);
      expect(dist.containsKey('null'), isFalse, reason: '分布不应有 null 桶');
      expect(dist.values.fold<int>(0, (int a, int b) => a + b), 1);

      final String log = lastImportLog();
      expect(log, contains('subject_id 分布'));
      debugPrint('[T3-套题] $log');
      debugPrint('[T3-套题] subject_id=$sid knowledge_node_id=$nodeId '
          '考点链=党建知识/性质宗旨理想');
    });
  });
}
