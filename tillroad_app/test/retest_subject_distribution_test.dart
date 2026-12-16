// 端到端复测脚本（本地 FFI + 真实 SQLite）：走完整 importQuestionsLocally，
// 从 AppLogger 抓取「导入完成」日志里的 subject_id 分布，验证「分布非空」。
//
// 为什么不是真机日志：本机无 adb 设备、无用户新上传的两份题库文件；
// 这里用工作区已有的两份真实题库文件做等价复测，日志来自同一段生产代码
// （local_import.dart:1732 的 AppLogger.info('IMPORT', '导入完成…分布…')），
// 只是运行在桌面 FFI 宿主而非 Android。核心判定点（subject_id 分布是否非空）
// 与运行环境无关，可作为可验证的等价证据。
//
// 用法：flutter test test/retest_subject_distribution_test.dart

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
    tempDir = await Directory.systemTemp.createTemp('retest_import_');
    LocalDb.debugPathOverride = p.join(tempDir.path, 'retest.db');
    await LocalDb.instance.close();
    kLocalDbReady = true;
    AppLogger.instance.resetForTest();
    AppLogger.instance.mirrorToConsole = true;
  });

  tearDown(() async {
    await LocalDb.instance.close();
    LocalDb.debugPathOverride = null;
    kLocalDbReady = false;
    if (tempDir.existsSync()) tempDir.deleteSync(recursive: true);
  });

  Future<String> seedProfileAndSubject(String subjectName) async {
    final dynamic db = await LocalDb.instance.database;
    final String now = nowIso();
    const String profileId = 'retest-profile';
    await LocalDaos.examProfiles.insert(db, <String, Object?>{
      Col.localId: profileId,
      Col.serverId: null,
      Col.syncState: SyncState.synced,
      Col.userId: kDemoUserId,
      'target_label': '复测目标',
      'status': 'active',
      Col.createdAt: now,
      Col.updatedAt: now,
      Col.version: 1,
    });
    await LocalDaos.subjects.insert(db, <String, Object?>{
      Col.localId: 'retest-subject-$subjectName',
      Col.serverId: null,
      Col.syncState: SyncState.synced,
      'exam_profile_id': profileId,
      'name': subjectName,
      Col.createdAt: now,
      Col.updatedAt: now,
      Col.version: 1,
    });
    return 'retest-subject-$subjectName';
  }

  Future<void> retest(String label, String filePath, String subjectName) async {
    final File file = File(filePath);
    if (!file.existsSync()) {
      fail('复测文件不存在：$filePath');
    }
    await seedProfileAndSubject(subjectName);
    AppLogger.instance.clearMemory();

    final ImportLocalResult result = await importQuestionsLocally(
      filename: p.basename(filePath),
      bytes: file.readAsBytesSync(),
      subjectMode: kImportSubjectModeFromFile,
    );

    final List<LogEntry> importLogs = AppLogger.instance.entries
        .where((LogEntry e) =>
            e.tag == 'IMPORT' && e.message.contains('导入完成'))
        .toList();
    final String logLine =
        importLogs.isEmpty ? '(未抓到导入完成日志)' : importLogs.last.message;

    // 抓生产日志原文打印，作为复测证据。
    debugPrint('[$label] $logLine');
    debugPrint('[$label] result: added=${result.added} '
        'duplicated=${result.duplicated} overwritten=${result.overwritten} '
        'failed=${result.failed} unmatched=${result.unmatchedSubjects.length} '
        'error=${result.error}');

    expect(result.error, isNull, reason: '[$label] 导入不该失败：${result.error}');
    expect(result.added + result.overwritten, greaterThan(0),
        reason: '[$label] 应有题目落库');
    expect(importLogs, isNotEmpty, reason: '[$label] 应抓到导入完成日志');
    expect(logLine, contains('subject_id 分布'),
        reason: '[$label] 日志应带 subject_id 分布');

    // 核心判定点：分布非空——分布 map 有 key，且没有任何 'null' 桶。
    // 不写死具体科目 id：精确匹配（文件1 → retest-s）与「未分类」兜底
    // （文件2 → ef5d07b0 新建 id）都算有效非空 subject_id。
    final RegExp distRe = RegExp(r'subject_id 分布：\{([^}]*)\}');
    final Match? distMatch = distRe.firstMatch(logLine);
    expect(distMatch, isNotNull, reason: '[$label] 日志应含 subject_id 分布 map');
    final List<String> keys = distMatch!.group(1)!.split(',').map(
      (String part) => part.split(':').first.trim(),
    ).where((String k) => k.isNotEmpty).toList();
    expect(keys, isNotEmpty, reason: '[$label] 分布 map 不应为空');
    for (final String key in keys) {
      expect(key, isNot('null'), reason: '[$label] 分布不应出现 null 桶：$key');
    }

    final dynamic db = await LocalDb.instance.database;
    final List<Map<String, Object?>> rows = await db.query('questions',
        where: 'user_id = ?', whereArgs: <Object?>[kDemoUserId]);
    final Set<Object?> subjectIds =
        rows.map((Map<String, Object?> r) => r['subject_id']).toSet();
    expect(subjectIds.isNotEmpty, isTrue, reason: '[$label] 落库题目 subject_id 非空');
    expect(subjectIds.contains(null), isFalse,
        reason: '[$label] 不应有 subject_id 为 NULL 的题目');
    debugPrint('[$label] 落库 subject_id 集合：$subjectIds');
  }

  test('复测文件1：questions.json（英语四六级题库）subject_id 分布非空', () async {
    final String repoRoot = p.join(Directory.current.path, '..');
    await retest('文件1', p.join(repoRoot, 'questions.json'), '英语四六级');
  });

  test('复测文件2：sample-04-ai-json.json（英语四级真题）subject_id 分布非空', () async {
    final String repoRoot = p.join(Directory.current.path, '..');
    await retest('文件2',
        p.join(repoRoot, 'tests', 'fixtures', 'questions', 'sample-04-ai-json.json'),
        '英语四六级');
  });
}
