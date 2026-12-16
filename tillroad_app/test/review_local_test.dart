// 阶段2b-2「复盘本地化」：六指标从本地表实时聚合 + review_cycles 本地 CRUD。
//
// 真 SQLite（sqflite ffi）覆盖：
//   1. 三种周期的 periodBounds（Asia/Shanghai 本地午夜 → UTC，左闭右开）；
//   2. 周复盘六口径：时点未关闭 / 层级分布 / 验证通过率 / 稳定性回退 / 目标进度 / 重开热点；
//   3. mock_exams 报告解析 + 总体 CV；
//   4. save → load 的 metrics JSON 往返保真；
//   5. markCompleted / delete；
//   6. 全空库不抛错、指标为 0 / null。

import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:tillroad_app/api/review_api.dart';
import 'package:tillroad_app/config/api_config.dart' show initializeApiToken;
import 'package:tillroad_app/config/local_config.dart' show kLocalDbReady;
import 'package:tillroad_app/local/dao/dao_base.dart' show Col, SyncState;
import 'package:tillroad_app/local/local_db.dart';
import 'package:tillroad_app/local/local_review.dart';

void main() {
  setUpAll(() {
    sqfliteFfiInit();
    LocalDb.debugFactoryOverride = databaseFactoryFfi;
    SharedPreferences.setMockInitialValues(<String, Object>{
      'api_token': 'review-local-test-token',
    });
  });

  late Directory tempDir;
  late String dbPath;

  setUp(() async {
    await initializeApiToken();
    tempDir = await Directory.systemTemp.createTemp('tillroad_review_local_');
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

  const String userId = 'u-review';
  final DateTime now = DateTime.utc(2026, 11, 18, 3, 0, 0); // 上海 2026-11-18 11:00

  Future<void> seedProfile(Database db, {String localId = 'ep-local'}) =>
      db.insert('exam_profiles', <String, Object?>{
        Col.localId: localId,
        Col.serverId: 'ep-wire-$localId',
        Col.syncState: SyncState.synced,
        'user_id': userId,
        'target_score': 90.0,
        'created_at': now.subtract(const Duration(days: 1)).toIso8601String(),
        'updated_at': now.subtract(const Duration(days: 1)).toIso8601String(),
      });

  Future<void> seedKnowledgeNode(Database db, String localId, String title) =>
      db.insert('knowledge_nodes', <String, Object?>{
        Col.localId: localId,
        Col.syncState: SyncState.synced,
        'subject_id': 'sub-x',
        'title': title,
        'created_at': now.toIso8601String(),
        'updated_at': now.toIso8601String(),
      });

  Future<void> seedTicket(
    Database db, {
    required String localId,
    required String createdAt,
    required String status,
    String? layer,
    String? nodeId,
    int reopenCount = 0,
  }) =>
      db.insert('defect_tickets', <String, Object?>{
        Col.localId: localId,
        Col.syncState: SyncState.synced,
        'user_id': userId,
        'knowledge_node_id': nodeId,
        'error_layer': layer,
        'status': status,
        'verification_round': 1,
        'reopen_count': reopenCount,
        'created_at': createdAt,
        'updated_at': createdAt,
      });

  Future<void> seedVerification(
    Database db, {
    required String localId,
    required String ticketLocalId,
    required String result,
    required String createdAt,
    int round = 1,
  }) =>
      db.insert('verifications', <String, Object?>{
        Col.localId: localId,
        Col.syncState: SyncState.synced,
        'defect_ticket_local_id': ticketLocalId,
        'stage': 'V1',
        'round': round,
        'result': result,
        'created_at': createdAt,
      });

  Future<void> seedPractice(
    Database db, {
    required String localId,
    required double accuracy,
    required String createdAt,
  }) =>
      db.insert('practice_sessions', <String, Object?>{
        Col.localId: localId,
        Col.syncState: SyncState.synced,
        'user_id': userId,
        'total': 10,
        'correct': (accuracy * 10).round(),
        'wrong': 10 - (accuracy * 10).round(),
        'accuracy': accuracy,
        'created_at': createdAt,
        'updated_at': createdAt,
      });

  String reportWith(List<bool?> flags) => jsonEncode(<String, Object?>{
        'questions': <Object?>[
          for (final bool? flag in flags)
            <String, Object?>{'is_correct': flag},
        ],
      });

  Future<void> seedMock(
    Database db, {
    required String serverId,
    required String report,
    required String createdAt,
  }) =>
      db.insert('mock_exams', <String, Object?>{
        Col.serverId: serverId,
        Col.syncState: SyncState.synced,
        'exam_profile_id': 'ep-local',
        'report': report,
        'submitted_at': createdAt,
        'created_at': createdAt,
        'updated_at': createdAt,
      });

  test('1 periodBounds 三种周期：本地 +08 午夜 → UTC，左闭右开', () {
    final String daily = currentLocalPeriod(ReviewCycleType.daily, now: now);
    expect(daily, '2026-11-18');
    final ({DateTime startUtc, DateTime endUtc}) d =
        localPeriodBounds(ReviewCycleType.daily, now: now);
    expect(
      d.startUtc.toIso8601String(),
      DateTime.utc(2026, 11, 17, 16).toIso8601String(),
    );
    expect(
      d.endUtc.toIso8601String(),
      DateTime.utc(2026, 11, 18, 16).toIso8601String(),
    );

    final String weekly = currentLocalPeriod(ReviewCycleType.weekly, now: now);
    expect(RegExp(r'^\d{4}-W\d{2}$').hasMatch(weekly), isTrue);
    final ({DateTime startUtc, DateTime endUtc}) w =
        localPeriodBounds(ReviewCycleType.weekly, now: now);
    expect(w.endUtc.difference(w.startUtc), const Duration(days: 7));
    expect(w.startUtc.hour, 16);
    expect(w.startUtc.add(const Duration(hours: 8)).weekday, DateTime.monday);

    final String monthly = currentLocalPeriod(ReviewCycleType.monthly, now: now);
    expect(monthly, '2026-11');
    final ({DateTime startUtc, DateTime endUtc}) m =
        localPeriodBounds(ReviewCycleType.monthly, now: now);
    expect(
      m.startUtc.toIso8601String(),
      DateTime.utc(2026, 10, 31, 16).toIso8601String(),
    );
    expect(
      m.endUtc.toIso8601String(),
      DateTime.utc(2026, 11, 30, 16).toIso8601String(),
    );
  });

  test('2 周复盘六指标按本地口径聚合', () async {
    final Database db = await openDb();
    await seedProfile(db);
    await seedKnowledgeNode(db, 'kn-a', '考点A');
    await seedKnowledgeNode(db, 'kn-b', '考点B');

    final ({DateTime startUtc, DateTime endUtc}) b =
        localPeriodBounds(ReviewCycleType.weekly, now: now);
    String at(int hours) =>
        b.startUtc.add(Duration(hours: hours)).toIso8601String();

    await seedTicket(
      db,
      localId: 'dt1',
      createdAt: at(1),
      status: 'DRAFT',
      layer: '认知',
      nodeId: 'kn-a',
      reopenCount: 5,
    );
    await seedTicket(
      db,
      localId: 'dt2',
      createdAt: at(2),
      status: 'V2',
      layer: '审题',
      nodeId: 'kn-a',
      reopenCount: 1,
    );
    await seedTicket(
      db,
      localId: 'dt3',
      createdAt: at(3),
      status: 'CLOSED',
      layer: '认知',
      nodeId: 'kn-b',
    );
    await seedTicket(
      db,
      localId: 'dt4',
      createdAt: at(4),
      status: 'REOPENED',
      layer: '',
      nodeId: 'kn-b',
      reopenCount: 3,
    );
    // 周期前建的单：只计入「时点量」openDefects，不计入周期增量指标。
    await seedTicket(
      db,
      localId: 'dt5',
      createdAt: b.startUtc.subtract(const Duration(days: 7)).toIso8601String(),
      status: 'ANALYZED',
      layer: '旧层',
    );
    // 周期后的单：任何指标都不计。
    await seedTicket(
      db,
      localId: 'dt6',
      createdAt: b.endUtc.add(const Duration(hours: 1)).toIso8601String(),
      status: 'DRAFT',
      layer: '未来',
    );

    await seedVerification(
      db,
      localId: 'v1',
      ticketLocalId: 'dt1',
      result: 'pass',
      createdAt: at(5),
    );
    await seedVerification(
      db,
      localId: 'v2',
      ticketLocalId: 'dt2',
      result: 'fail',
      createdAt: at(6),
    );
    await seedVerification(
      db,
      localId: 'v3',
      ticketLocalId: 'dt3',
      result: 'pending',
      createdAt: at(7),
    );
    await seedVerification(
      db,
      localId: 'v4',
      ticketLocalId: 'dt1',
      result: 'pass',
      createdAt: b.startUtc.subtract(const Duration(hours: 1)).toIso8601String(),
      round: 2,
    );

    // 只有 1 个练习样本 → 稳定性回退后仍不足 2 个 → null。
    await seedPractice(db, localId: 'ps1', accuracy: 0.75, createdAt: at(8));

    final ReviewCycle cycle = await buildLocalReviewCycle(
      db,
      userId: userId,
      type: ReviewCycleType.weekly,
      now: now,
    );
    final ReviewMetrics m = cycle.metrics;

    expect(m.openDefects.total, 4);
    expect(m.openDefects.byStatus.length, 7);
    expect(m.openDefects.byStatus['DRAFT'], 1);
    expect(m.openDefects.byStatus['V2'], 1);
    expect(m.openDefects.byStatus['REOPENED'], 1);
    expect(m.openDefects.byStatus['ANALYZED'], 1);
    expect(m.openDefects.byStatus['ACTION_DONE'], 0);

    expect(m.layerDist, <String, int>{'认知': 2, '审题': 1, 'unclassified': 1});

    expect(m.verifyPassRate.pass, 1);
    expect(m.verifyPassRate.fail, 1);
    expect(m.verifyPassRate.total, 2);
    expect(m.verifyPassRate.rate, 0.5);

    expect(m.mockStability, isNull);

    expect(m.targetProgress.targetScore, 90.0);
    expect(m.targetProgress.latestMockScore, 75.0);
    expect(m.targetProgress.rate, closeTo(0.8333, 0.0001));

    expect(
      m.reopenHotspots.map((ReopenHotspot h) => h.knowledgeNodeId).toList(),
      <String>['kn-a', 'kn-b'],
    );
    expect(m.reopenHotspots.first.reopenCountSum, 6);
    expect(m.reopenHotspots.first.title, '考点A');
    expect(m.reopenHotspots.last.reopenCountSum, 3);
  });

  test('3 mock_exams 报告解析 + 总体 CV 稳定性', () async {
    final Database db = await openDb();
    await seedProfile(db);
    final ({DateTime startUtc, DateTime endUtc}) b =
        localPeriodBounds(ReviewCycleType.weekly, now: now);
    String at(int hours) =>
        b.startUtc.add(Duration(hours: hours)).toIso8601String();

    // 0.8 / 0.4 → μ=0.6，σ=0.2，CV=0.333333。
    await seedMock(
      db,
      serverId: 'm1',
      report: reportWith(<bool?>[true, true, true, true, false]),
      createdAt: at(1),
    );
    await seedMock(
      db,
      serverId: 'm2',
      report: reportWith(<bool?>[true, true, false, false, false]),
      createdAt: at(2),
    );

    final ReviewMetrics m = (await buildLocalReviewCycle(
      db,
      userId: userId,
      type: ReviewCycleType.weekly,
      now: now,
    )).metrics;
    expect(m.mockStability, closeTo(0.333333, 0.000001));
    expect(m.targetProgress.latestMockScore, 40.0);
    expect(m.targetProgress.rate, closeTo(0.4444, 0.0001));
  });

  test('4 save → load 的 metrics JSON 往返保真', () async {
    final Database db = await openDb();
    final ReviewCycle built = await buildLocalReviewCycle(
      db,
      userId: userId,
      type: ReviewCycleType.daily,
      now: now,
    );
    await saveLocalReviewCycle(db, built);

    final List<ReviewCycle> loaded = await loadLocalReviewCycles(db, userId);
    expect(loaded.length, 1);
    final ReviewCycle got = loaded.first;
    expect(got.id, built.id);
    expect(got.period, built.period);
    expect(got.cycleType, ReviewCycleType.daily);
    expect(got.completed, isFalse);

    final ReviewMetrics a = built.metrics;
    final ReviewMetrics b = got.metrics;
    expect(b.openDefects.total, a.openDefects.total);
    expect(b.openDefects.byStatus, a.openDefects.byStatus);
    expect(b.layerDist, a.layerDist);
    expect(b.verifyPassRate.pass, a.verifyPassRate.pass);
    expect(b.verifyPassRate.fail, a.verifyPassRate.fail);
    expect(b.verifyPassRate.total, a.verifyPassRate.total);
    expect(b.verifyPassRate.rate, a.verifyPassRate.rate);
    expect(b.mockStability, a.mockStability);
    expect(b.targetProgress.targetScore, a.targetProgress.targetScore);
    expect(b.targetProgress.latestMockScore, a.targetProgress.latestMockScore);
    expect(b.targetProgress.rate, a.targetProgress.rate);
    expect(b.reopenHotspots.length, a.reopenHotspots.length);
    for (int i = 0; i < a.reopenHotspots.length; i++) {
      expect(b.reopenHotspots[i].knowledgeNodeId,
          a.reopenHotspots[i].knowledgeNodeId);
      expect(b.reopenHotspots[i].title, a.reopenHotspots[i].title);
      expect(b.reopenHotspots[i].reopenCountSum,
          a.reopenHotspots[i].reopenCountSum);
    }

    expect(
      await loadLocalReviewCycles(db, userId, type: ReviewCycleType.weekly),
      isEmpty,
    );
  });

  test('5 markCompleted / delete 生效', () async {
    final Database db = await openDb();
    final ReviewCycle built = await buildLocalReviewCycle(
      db,
      userId: userId,
      type: ReviewCycleType.monthly,
      now: now,
    );
    await saveLocalReviewCycle(db, built);

    await markLocalReviewCompleted(db, built.id);
    final ReviewCycle got = (await loadLocalReviewCycles(db, userId)).single;
    expect(got.completed, isTrue);
    expect(got.version, 2);

    await deleteLocalReviewCycle(db, built.id);
    expect(await loadLocalReviewCycles(db, userId), isEmpty);
  });

  test('6 全空库指标为 0 / null 且不抛错', () async {
    final Database db = await openDb();
    final ReviewMetrics m = (await buildLocalReviewCycle(
      db,
      userId: userId,
      type: ReviewCycleType.weekly,
      now: now,
    )).metrics;

    expect(m.openDefects.total, 0);
    expect(m.openDefects.byStatus.length, 7);
    expect(m.openDefects.byStatus.values.every((int v) => v == 0), isTrue);
    expect(m.layerDist, isEmpty);
    expect(m.verifyPassRate.pass, 0);
    expect(m.verifyPassRate.fail, 0);
    expect(m.verifyPassRate.total, 0);
    expect(m.verifyPassRate.rate, isNull);
    expect(m.mockStability, isNull);
    expect(m.targetProgress.targetScore, isNull);
    expect(m.targetProgress.latestMockScore, isNull);
    expect(m.targetProgress.rate, isNull);
    expect(m.reopenHotspots, isEmpty);
    expect(await loadLocalReviewCycles(db, userId), isEmpty);
  });
}
