// 本地复盘聚合 helper：全部指标从本地表实时计算，不依赖云端 /review-cycles。
// 仅使用 sqflite 的 DatabaseExecutor 做只读聚合 + review_cycles 表读写；不触碰 write_queue。
library;

import 'dart:convert';
import 'dart:math' as math;

import 'package:sqflite/sqflite.dart' show ConflictAlgorithm, DatabaseExecutor;

import '../api/review_api.dart';
import 'dao/dao_base.dart' show SyncState, nowIso;

/// Asia/Shanghai 无夏令时，固定 +08:00。
const Duration _shanghaiOffset = Duration(hours: 8);

String _pad2(int v) => v.toString().padLeft(2, '0');

/// 与 server/review_period.mjs currentPeriod 等价的本地周期标签。
/// daily→'YYYY-MM-DD'，weekly→'YYYY-Www'（ISO 周，周一起、含 1 月 4 日的那一周为第 1 周），monthly→'YYYY-MM'。
String currentLocalPeriod(ReviewCycleType type, {DateTime? now}) {
  final DateTime local = (now ?? DateTime.now()).toUtc().add(_shanghaiOffset);
  final int y = local.year;
  final int m = local.month;
  final int d = local.day;
  switch (type) {
    case ReviewCycleType.daily:
      return '$y-${_pad2(m)}-${_pad2(d)}';
    case ReviewCycleType.monthly:
      return '$y-${_pad2(m)}';
    case ReviewCycleType.weekly:
      final ({int isoYear, int week}) iso = _isoWeekOf(y, m, d);
      return '${iso.isoYear}-W${_pad2(iso.week)}';
  }
}

({int isoYear, int week}) _isoWeekOf(int y, int m, int d) {
  final DateTime dt = DateTime.utc(y, m, d);
  final DateTime thursday = dt.add(Duration(days: 4 - dt.weekday));
  final int isoYear = thursday.year;
  final DateTime yearStart = DateTime.utc(isoYear, 1, 1);
  final int week = ((thursday.difference(yearStart).inDays + 1) / 7).ceil();
  return (isoYear: isoYear, week: week);
}
/// 与 server/review_period.mjs periodBounds 等价：左闭右开 [startUtc, endUtc)。
/// [period] 为空时按 [now] 生成当前周期。
({DateTime startUtc, DateTime endUtc}) localPeriodBounds(
  ReviewCycleType type, {
  DateTime? now,
  String? period,
}) {
  final String p = (period != null && period.trim().isNotEmpty)
      ? period.trim()
      : currentLocalPeriod(type, now: now);

  late final DateTime firstLocalDay;
  late final DateTime nextLocalDay;
  switch (type) {
    case ReviewCycleType.daily:
      final List<String> parts = p.split('-');
      final int y = int.parse(parts[0]);
      final int m = int.parse(parts[1]);
      final int d = int.parse(parts[2]);
      firstLocalDay = DateTime.utc(y, m, d);
      nextLocalDay = DateTime.utc(y, m, d + 1);
      break;
    case ReviewCycleType.monthly:
      final List<String> parts = p.split('-');
      final int y = int.parse(parts[0]);
      final int m = int.parse(parts[1]);
      firstLocalDay = DateTime.utc(y, m, 1);
      nextLocalDay = DateTime.utc(y, m + 1, 1);
      break;
    case ReviewCycleType.weekly:
      final List<String> parts = p.split('-W');
      final int isoYear = int.parse(parts[0]);
      final int week = int.parse(parts[1]);
      final DateTime jan4 = DateTime.utc(isoYear, 1, 4);
      final DateTime week1Monday = jan4.subtract(Duration(days: jan4.weekday - 1));
      final DateTime monday = week1Monday.add(Duration(days: (week - 1) * 7));
      firstLocalDay = monday;
      nextLocalDay = monday.add(const Duration(days: 7));
      break;
  }

  return (
    startUtc: firstLocalDay.subtract(_shanghaiOffset),
    endUtc: nextLocalDay.subtract(_shanghaiOffset),
  );
}

int _asInt(Object? value) {
  if (value is int) return value;
  if (value is num) return value.toInt();
  if (value is String) return int.tryParse(value) ?? 0;
  return 0;
}

double? _asDoubleOrNull(Object? value) {
  if (value == null) return null;
  if (value is num) return value.toDouble();
  if (value is String) return double.tryParse(value);
  return null;
}

double _round4(double v) => (v * 10000).round() / 10000;
double _round6(double v) => (v * 1000000).round() / 1000000;

/// 总体变异系数 σ/μ；有效样本 < 2 或 μ==0 时返回 null。
double? _coefficientOfVariation(List<double> values) {
  if (values.length < 2) return null;
  final double mean = values.reduce((double a, double b) => a + b) / values.length;
  if (mean == 0) return null;
  final double variance = values.fold<double>(
        0.0, (double sum, double x) => sum + (x - mean) * (x - mean),
      ) /
      values.length;
  return _round6(math.sqrt(variance) / mean);
}

Map<String, Object?> _asStringKeyMap(Object? raw) {
  if (raw is Map) return raw.cast<String, Object?>();
  if (raw is String) {
    try {
      final Object? decoded = jsonDecode(raw);
      if (decoded is Map) return decoded.cast<String, Object?>();
    } catch (_) {
      // 坏 JSON 视作空。
    }
  }
  return <String, Object?>{};
}

/// 从 mock_exams.report（JSON 字符串或已解码 Map）取 0~1 的准确率。
/// 优先 report.overall.accuracy；否则用 questions[].is_correct（true/false 计分母，null 跳过）。
double? _accuracyFromReport(Object? raw) {
  final Map<String, Object?> report = _asStringKeyMap(raw);
  if (report.isEmpty) return null;

  final Object? overall = report['overall'];
  if (overall is Map) {
    final double? accuracy = _asDoubleOrNull(overall.cast<String, Object?>()['accuracy']);
    if (accuracy != null) return accuracy;
  }

  final Object? questions = report['questions'];
  if (questions is! List) return null;
  int correct = 0;
  int total = 0;
  for (final Object? q in questions) {
    if (q is! Map) continue;
    final Object? flag = q.cast<String, Object?>()['is_correct'];
    if (flag == true || (flag is num && flag == 1)) {
      correct++;
      total++;
    } else if (flag == false || (flag is num && flag == 0)) {
      total++;
    }
    // null / 其它值跳过。
  }
  return total == 0 ? null : correct / total;
}

const List<String> _openStatuses = <String>[
  'DRAFT',
  'ANALYZED',
  'ACTION_DONE',
  'V1',
  'V2',
  'V3',
  'REOPENED',
];

/// 按本地表实时聚合六个指标，构造（但不写库）一条 [ReviewCycle]。
Future<ReviewCycle> buildLocalReviewCycle(
  DatabaseExecutor db, {
  required String userId,
  required ReviewCycleType type,
  String? period,
  DateTime? now,
}) async {
  final String resolvedPeriod =
      (period != null && period.trim().isNotEmpty) ? period.trim() : currentLocalPeriod(type, now: now);
  final ({DateTime startUtc, DateTime endUtc}) bounds =
      localPeriodBounds(type, now: now, period: resolvedPeriod);
  final String startIso = bounds.startUtc.toIso8601String();
  final String endIso = bounds.endUtc.toIso8601String();
  final DateTime createdAt = now ?? DateTime.now();

  // 1) openDefects：时点量（created_at < end，未关闭），七态白名单补零。
  final Map<String, int> byStatus = <String, int>{
    for (final String status in _openStatuses) status: 0,
  };
  for (final Map<String, Object?> row in await db.rawQuery(
    'SELECT status, COUNT(*) AS n FROM defect_tickets '
    'WHERE user_id = ? AND status <> ? AND created_at < ? GROUP BY status',
    <Object?>[userId, 'CLOSED', endIso],
  )) {
    final String status = '${row['status']}';
    if (byStatus.containsKey(status)) byStatus[status] = _asInt(row['n']);
  }
  final int openTotal = byStatus.values.fold<int>(0, (int a, int b) => a + b);
  final OpenDefects openDefects = OpenDefects(total: openTotal, byStatus: byStatus);

  // 2) layerDist：周期内新建，空白层归入 unclassified。
  final Map<String, int> layerDist = <String, int>{};
  for (final Map<String, Object?> row in await db.rawQuery(
    'SELECT COALESCE(NULLIF(TRIM(error_layer), \'\'), \'unclassified\') AS layer, '
    'COUNT(*) AS n FROM defect_tickets '
    'WHERE user_id = ? AND created_at >= ? AND created_at < ? GROUP BY layer '
    'ORDER BY n DESC, layer ASC',
    <Object?>[userId, startIso, endIso],
  )) {
    layerDist['${row['layer']}'] = _asInt(row['n']);
  }

  // 3) verifyPassRate：verifications JOIN defect_tickets，只数 pass/fail，按验证时间窗。
  int pass = 0;
  int fail = 0;
  for (final Map<String, Object?> row in await db.rawQuery(
    'SELECT v.result AS r, COUNT(*) AS n FROM verifications v '
    'JOIN defect_tickets dt ON v.defect_ticket_local_id = dt.local_id '
    'WHERE dt.user_id = ? AND v.created_at >= ? AND v.created_at < ? '
    "AND v.result IN ('pass', 'fail') GROUP BY v.result",
    <Object?>[userId, startIso, endIso],
  )) {
    if ('${row['r']}' == 'pass') {
      pass = _asInt(row['n']);
    } else if ('${row['r']}' == 'fail') {
      fail = _asInt(row['n']);
    }
  }
  final int verifyTotal = pass + fail;
  final VerifyPassRate verifyPassRate = VerifyPassRate(
    pass: pass,
    fail: fail,
    total: verifyTotal,
    rate: verifyTotal == 0 ? null : _round4(pass / verifyTotal),
  );

  // 最新 exam_profile（同一时间按 local_id 倒序打破平局）。
  final List<Map<String, Object?>> profiles = await db.rawQuery(
    'SELECT local_id, target_score FROM exam_profiles '
    'WHERE user_id = ? ORDER BY created_at DESC, local_id DESC LIMIT 1',
    <Object?>[userId],
  );
  final Map<String, Object?>? profile = profiles.isEmpty ? null : profiles.first;
  final double? targetScore = profile == null ? null : _asDoubleOrNull(profile['target_score']);
  final Object? profileId = profile == null ? null : profile['local_id'];

  // 4) mockStability：截止 end 的最近 3 次已提交模考准确率算总体 CV；不足 2 个样本回退 practice_sessions。
  double? mockStability;
  if (profileId != null) {
    final List<Map<String, Object?>> mocks = await db.rawQuery(
      'SELECT report FROM mock_exams WHERE exam_profile_id = ? AND report IS NOT NULL '
      'AND created_at < ? ORDER BY updated_at DESC, server_id DESC LIMIT 3',
      <Object?>[profileId, endIso],
    );
    final List<double> mockAccuracies = <double>[];
    for (final Map<String, Object?> row in mocks) {
      final double? acc = _accuracyFromReport(row['report']);
      if (acc != null) mockAccuracies.add(acc);
    }
    mockStability = _coefficientOfVariation(mockAccuracies);
  }
  if (mockStability == null) {
    final List<Map<String, Object?>> practices = await db.rawQuery(
      'SELECT accuracy FROM practice_sessions WHERE user_id = ? AND accuracy IS NOT NULL '
      'ORDER BY created_at DESC, local_id DESC LIMIT 3',
      <Object?>[userId],
    );
    final List<double> practiceAccuracies = <double>[];
    for (final Map<String, Object?> row in practices) {
      final double? acc = _asDoubleOrNull(row['accuracy']);
      if (acc != null) practiceAccuracies.add(acc);
    }
    mockStability = _coefficientOfVariation(practiceAccuracies);
  }

  // 5) targetProgress：周期内最近一次已提交模考 accuracy*100；无则 practice_sessions.accuracy*100。
  double? latestMockScore;
  if (profileId != null) {
    final List<Map<String, Object?>> inWindow = await db.rawQuery(
      'SELECT report FROM mock_exams WHERE exam_profile_id = ? AND report IS NOT NULL '
      'AND created_at >= ? AND created_at < ? '
      'ORDER BY created_at DESC, server_id DESC LIMIT 1',
      <Object?>[profileId, startIso, endIso],
    );
    if (inWindow.isNotEmpty) {
      final double? acc = _accuracyFromReport(inWindow.first['report']);
      if (acc != null) latestMockScore = _round6(acc * 100);
    }
  }
  if (latestMockScore == null) {
    final List<Map<String, Object?>> practices = await db.rawQuery(
      'SELECT accuracy FROM practice_sessions WHERE user_id = ? AND accuracy IS NOT NULL '
      'ORDER BY created_at DESC, local_id DESC LIMIT 1',
      <Object?>[userId],
    );
    if (practices.isNotEmpty) {
      final double? acc = _asDoubleOrNull(practices.first['accuracy']);
      if (acc != null) latestMockScore = _round6(acc * 100);
    }
  }
  final double? targetRate = (latestMockScore == null ||
          targetScore == null ||
          targetScore == 0)
      ? null
      : _round4(latestMockScore / targetScore);
  final TargetProgress targetProgress = TargetProgress(
    targetScore: targetScore,
    latestMockScore: latestMockScore,
    rate: targetRate,
  );

  // 6) reopenHotspots：周期内新建、reopen_count>0，按 node 汇总 top5。
  final List<ReopenHotspot> reopenHotspots = <ReopenHotspot>[];
  for (final Map<String, Object?> row in await db.rawQuery(
    'SELECT dt.knowledge_node_id AS node, SUM(dt.reopen_count) AS total '
    'FROM defect_tickets dt '
    'WHERE dt.user_id = ? AND dt.created_at >= ? AND dt.created_at < ? '
    'AND dt.knowledge_node_id IS NOT NULL AND dt.reopen_count > 0 '
    'GROUP BY dt.knowledge_node_id ORDER BY total DESC, dt.knowledge_node_id ASC LIMIT 5',
    <Object?>[userId, startIso, endIso],
  )) {
    final String nodeId = '${row['node']}';
    String? title;
    final List<Map<String, Object?>> nodes = await db.rawQuery(
      'SELECT title FROM knowledge_nodes WHERE local_id = ? OR server_id = ? LIMIT 1',
      <Object?>[nodeId, nodeId],
    );
    if (nodes.isNotEmpty && nodes.first['title'] != null) {
      title = '${nodes.first['title']}';
    }
    reopenHotspots.add(ReopenHotspot(
      knowledgeNodeId: nodeId,
      title: title,
      reopenCountSum: _asInt(row['total']),
    ));
  }

  final ReviewMetrics metrics = ReviewMetrics(
    openDefects: openDefects,
    layerDist: layerDist,
    verifyPassRate: verifyPassRate,
    mockStability: mockStability,
    targetProgress: targetProgress,
    reopenHotspots: reopenHotspots,
  );

  return ReviewCycle(
    id: 'local-$resolvedPeriod',
    userId: userId,
    cycleType: type,
    period: resolvedPeriod,
    metrics: metrics,
    completed: false,
    version: 1,
    createdAt: createdAt,
    periodStartAt: bounds.startUtc,
    periodEndAt: bounds.endUtc,
    timeZone: 'Asia/Shanghai',
  );
}

Map<String, Object?> _metricsToJson(ReviewMetrics m) {
  return <String, Object?>{
    'open_defects': <String, Object?>{
      'total': m.openDefects.total,
      'by_status': <String, int>{...m.openDefects.byStatus},
    },
    'layer_dist': <String, int>{...m.layerDist},
    'verify_pass_rate': <String, Object?>{
      'pass': m.verifyPassRate.pass,
      'fail': m.verifyPassRate.fail,
      'total': m.verifyPassRate.total,
      'rate': m.verifyPassRate.rate,
    },
    'mock_stability': m.mockStability,
    'target_progress': <String, Object?>{
      'target_score': m.targetProgress.targetScore,
      'latest_mock_score': m.targetProgress.latestMockScore,
      'rate': m.targetProgress.rate,
    },
    'reopen_hotspots': <Object?>[
      for (final ReopenHotspot h in m.reopenHotspots)
        <String, Object?>{
          'knowledge_node_id': h.knowledgeNodeId,
          'title': h.title,
          'reopen_count_sum': h.reopenCountSum,
        },
    ],
  };
}

ReviewMetrics _metricsFromJson(Object? raw) {
  final Map<String, Object?> root = _asStringKeyMap(raw);

  final Map<String, Object?> openRaw = _asStringKeyMap(root['open_defects']);
  final Map<String, Object?> statusRaw = _asStringKeyMap(openRaw['by_status']);
  final Map<String, int> byStatus = <String, int>{
    for (final MapEntry<String, Object?> entry in statusRaw.entries)
      entry.key: _asInt(entry.value),
  };
  final OpenDefects openDefects = OpenDefects(
    total: _asInt(openRaw['total']),
    byStatus: byStatus,
  );

  final Map<String, Object?> layerRaw = _asStringKeyMap(root['layer_dist']);
  final Map<String, int> layerDist = <String, int>{
    for (final MapEntry<String, Object?> entry in layerRaw.entries)
      entry.key: _asInt(entry.value),
  };

  final Map<String, Object?> verifyRaw = _asStringKeyMap(root['verify_pass_rate']);
  final VerifyPassRate verifyPassRate = VerifyPassRate(
    pass: _asInt(verifyRaw['pass']),
    fail: _asInt(verifyRaw['fail']),
    total: _asInt(verifyRaw['total']),
    rate: _asDoubleOrNull(verifyRaw['rate']),
  );

  final Map<String, Object?> targetRaw = _asStringKeyMap(root['target_progress']);
  final TargetProgress targetProgress = TargetProgress(
    targetScore: _asDoubleOrNull(targetRaw['target_score']),
    latestMockScore: _asDoubleOrNull(targetRaw['latest_mock_score']),
    rate: _asDoubleOrNull(targetRaw['rate']),
  );

  final Object? hotspotsRaw = root['reopen_hotspots'];
  final List<ReopenHotspot> reopenHotspots = <ReopenHotspot>[];
  if (hotspotsRaw is List) {
    for (final Object? item in hotspotsRaw) {
      final Map<String, Object?> h = _asStringKeyMap(item);
      reopenHotspots.add(ReopenHotspot(
        knowledgeNodeId: '${h['knowledge_node_id']}',
        title: h['title'] == null ? null : '${h['title']}',
        reopenCountSum: _asInt(h['reopen_count_sum']),
      ));
    }
  }

  return ReviewMetrics(
    openDefects: openDefects,
    layerDist: layerDist,
    verifyPassRate: verifyPassRate,
    mockStability: _asDoubleOrNull(root['mock_stability']),
    targetProgress: targetProgress,
    reopenHotspots: reopenHotspots,
  );
}

/// 从本地 review_cycles 表读取已保存的复盘（metrics JSON 反序列化）。
Future<List<ReviewCycle>> loadLocalReviewCycles(
  DatabaseExecutor db,
  String userId, {
  ReviewCycleType? type,
}) async {
  final String where = type == null
      ? 'user_id = ?'
      : 'user_id = ? AND cycle_type = ?';
  final List<Object?> args = <Object?>[
    userId,
    if (type != null) type.wire,
  ];
  final List<Map<String, Object?>> rows = await db.rawQuery(
    'SELECT * FROM review_cycles WHERE $where '
    'ORDER BY period DESC, created_at DESC, server_id DESC',
    args,
  );

  return <ReviewCycle>[
    for (final Map<String, Object?> row in rows)
      ReviewCycle(
        id: '${row['server_id']}',
        userId: '${row['user_id']}',
        cycleType: ReviewCycleType.fromWire(row['cycle_type'] as String?),
        period: '${row['period']}',
        metrics: _metricsFromJson(_asStringKeyMap(row['metrics'])),
        completed: row['completed'] == 1 || row['completed'] == true,
        version: _asInt(row['version']) == 0 ? 1 : _asInt(row['version']),
        createdAt: DateTime.tryParse('${row['created_at']}') ??
            DateTime.fromMillisecondsSinceEpoch(0),
      ),
  ];
}

/// 写入（覆盖）本地 review_cycles 表。纯本地写，不触碰 write_queue。
Future<void> saveLocalReviewCycle(DatabaseExecutor db, ReviewCycle cycle) async {
  final String createdIso = cycle.createdAt.toUtc().toIso8601String();
  await db.insert(
    'review_cycles',
    <String, Object?>{
      'server_id': cycle.id,
      'sync_state': SyncState.pendingCreate,
      'user_id': cycle.userId,
      'cycle_type': cycle.cycleType.wire,
      'period': cycle.period,
      'metrics': jsonEncode(_metricsToJson(cycle.metrics)),
      'completed': cycle.completed ? 1 : 0,
      'created_at': createdIso,
      'updated_at': nowIso(),
      'version': cycle.version,
    },
    conflictAlgorithm: ConflictAlgorithm.replace,
  );
}

Future<void> markLocalReviewCompleted(DatabaseExecutor db, String id) async {
  await db.rawUpdate(
    'UPDATE review_cycles SET completed = 1, version = version + 1, updated_at = ? '
    'WHERE server_id = ?',
    <Object?>[nowIso(), id],
  );
}

Future<void> deleteLocalReviewCycle(DatabaseExecutor db, String id) async {
  await db.delete(
    'review_cycles',
    where: 'server_id = ?',
    whereArgs: <Object?>[id],
  );
}
