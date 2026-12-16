// 验证门禁 / 许可时间 / 设备信息 / 网络场景 的纯函数与 MockClient 单测
// （m53225 C3/C4；T5 加固）。
//
// 不连真实网络、不启完整 App：只测 decision 纯函数、prefs 缓存读写、
// device_id 生成稳定性，以及 verifyLicenseWithRetry + MockClient 的门禁结局。
import 'dart:io' show SocketException;

import 'package:flutter/cupertino.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:tillroad_app/api/user_api.dart' show UserProfile;
import 'package:tillroad_app/config/api_config.dart'
    show kCurrentUserIdPrefsKey, kDemoUserId, setCurrentUserId;
import 'package:tillroad_app/config/device_info.dart';
import 'package:tillroad_app/utils/license_cache.dart';
import 'package:tillroad_app/widgets/license_gate.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  final DateTime now = DateTime.utc(2026, 12, 15, 10, 0, 0);
  final DateTime future = now.add(const Duration(days: 300));
  final DateTime past = now.subtract(const Duration(days: 1));

  group('decideLicenseGate', () {
    test('无 Token → enterToken（先走 Token 页）', () {
      expect(
        decideLicenseGate(
          hasToken: false,
          cache: LicenseCache(licenseExpiresAt: future, lastVerifiedAt: now),
          now: now,
        ),
        LicenseGateAction.enterToken,
      );
    });

    test('有 Token 但没有许可缓存 → forceVerify', () {
      expect(
        decideLicenseGate(
          hasToken: true,
          cache: const LicenseCache(),
          now: now,
        ),
        LicenseGateAction.forceVerify,
      );
    });

    test('缓存许可已过期 → forceVerify（不可跳过）', () {
      expect(
        decideLicenseGate(
          hasToken: true,
          cache: LicenseCache(licenseExpiresAt: past, lastVerifiedAt: past),
          now: now,
        ),
        LicenseGateAction.forceVerify,
      );
    });

    test('许可刚好等于当前时刻 → 视为已过期 forceVerify', () {
      expect(
        decideLicenseGate(
          hasToken: true,
          cache: LicenseCache(licenseExpiresAt: now, lastVerifiedAt: now),
          now: now,
        ),
        LicenseGateAction.forceVerify,
      );
    });

    test('5 天内验证过且许可未过期 → enterApp', () {
      expect(
        decideLicenseGate(
          hasToken: true,
          cache: LicenseCache(
            licenseExpiresAt: future,
            lastVerifiedAt: now.subtract(const Duration(days: 4)),
          ),
          now: now,
        ),
        LicenseGateAction.enterApp,
      );
    });

    test('距上次验证正好 5 天 → softVerify（可跳过）', () {
      expect(
        decideLicenseGate(
          hasToken: true,
          cache: LicenseCache(
            licenseExpiresAt: future,
            lastVerifiedAt: now.subtract(const Duration(days: 5)),
          ),
          now: now,
        ),
        LicenseGateAction.softVerify,
      );
    });

    test('超过 5 天但许可仍有效 → softVerify', () {
      expect(
        decideLicenseGate(
          hasToken: true,
          cache: LicenseCache(
            licenseExpiresAt: future,
            lastVerifiedAt: now.subtract(const Duration(days: 6)),
          ),
          now: now,
        ),
        LicenseGateAction.softVerify,
      );
    });
  });

  group('license cache 持久化', () {
    setUp(() => SharedPreferences.setMockInitialValues(<String, Object>{}));

    test('save → read 往返保持 UTC 毫秒', () async {
      await saveLicenseCache(expiresAt: future, verifiedAt: now);
      final LicenseCache cache = await readLicenseCache();
      expect(cache.licenseExpiresAt, future);
      expect(cache.lastVerifiedAt, now);
    });

    test('clear 只删许可与验证时间，不动 device_id', () async {
      SharedPreferences.setMockInitialValues(<String, Object>{
        kDeviceIdPrefsKey: 'dev-abc',
        kLicenseExpiresAtPrefsKey: future.toIso8601String(),
        kLastVerifiedAtPrefsKey: now.toIso8601String(),
        'api_token': 'tk_x',
      });
      await clearLicenseCache();
      final SharedPreferences p = await SharedPreferences.getInstance();
      expect(p.getString(kDeviceIdPrefsKey), 'dev-abc');
      expect(p.getString('api_token'), 'tk_x');
      expect(p.getString(kLicenseExpiresAtPrefsKey), isNull);
      expect(p.getString(kLastVerifiedAtPrefsKey), isNull);
      expect(kLicenseOfflineUntil.value, isNull);
    });

    test('损坏的 ISO 串回落为「从未验证过」', () async {
      SharedPreferences.setMockInitialValues(<String, Object>{
        kLicenseExpiresAtPrefsKey: 'not-a-date',
        kLastVerifiedAtPrefsKey: '第 5 天',
      });
      final LicenseCache cache = await readLicenseCache();
      expect(cache.licenseExpiresAt, isNull);
      expect(cache.lastVerifiedAt, isNull);
    });
  });

  group('格式与设备信息', () {
    test('formatLicenseDate / formatLicenseDateTime 空值兜底', () {
      expect(formatLicenseDate(null), '—');
      expect(formatLicenseDateTime(null), '未知');
    });

    test('formatLicenseDate 输出 YYYY-MM-DD（本地时区）', () {
      final DateTime d = DateTime(2027, 1, 5, 12, 30).toUtc();
      expect(formatLicenseDate(d), '2027-01-05');
      expect(formatLicenseDateTime(d).startsWith('2027-01-05 '), isTrue);
    });

    test('getOrCreateDeviceId 同一台设备多次调用返回同一个值', () async {
      SharedPreferences.setMockInitialValues(<String, Object>{});
      final String a = await getOrCreateDeviceId();
      final String b = await getOrCreateDeviceId();
      expect(a, isNotEmpty);
      expect(a.length, lessThanOrEqualTo(128));
      expect(a, b);
      final SharedPreferences p = await SharedPreferences.getInstance();
      expect(p.getString(kDeviceIdPrefsKey), a);
    });
  });

  // ── T5：门禁网络场景（非 UI 路径，MockClient 注入）────────────────────────
  // 用户约束：409 删设备弹窗 + 8 轮重试属 UI，不进这里；覆盖
  //   ①缓存未过期+无网 → enterApp   ②无缓存+无网 → forceVerify/network
  //   ③/me 成功 → settleIdentity 真实落 persistCurrentUserId
  //   ④/me 401 / 缺 id → id 不污染、离线宽限（缓存 + 提示条）不误清
  group('T5 门禁网络场景（MockClient）', () {
    const Map<String, String> jsonHeaders = <String, String>{
      'content-type': 'application/json',
    };
    const String verifyOkBody =
        '{"license_expires_at":"2027-01-01T00:00:00Z","device_count":1,"devices":[]}';

    late String originalUserId;

    setUp(() {
      originalUserId = kDemoUserId;
      SharedPreferences.setMockInitialValues(<String, Object>{});
      kLicenseOfflineUntil.value = null;
    });

    tearDown(() {
      setCurrentUserId(originalUserId);
      kLicenseOfflineUntil.value = null;
    });

    Future<BuildContext> pumpGateContext(WidgetTester tester) async {
      const Key key = Key('license-gate-test-root');
      await tester.pumpWidget(CupertinoApp(home: SizedBox(key: key)));
      return tester.element(find.byKey(key));
    }

    http.Client mockGateClient({
      required String verifyBody,
      required int verifyStatus,
      required String meBody,
      required int meStatus,
    }) {
      return MockClient((http.Request request) async {
        if (request.url.path.endsWith('/auth/verify')) {
          return http.Response(verifyBody, verifyStatus, headers: jsonHeaders);
        }
        if (request.url.path.endsWith('/me')) {
          return http.Response(meBody, meStatus, headers: jsonHeaders);
        }
        return http.Response('{}', 404, headers: jsonHeaders);
      });
    }

    test('① 缓存未过期 → enterApp（无网也直接放行，不触发 verify）', () {
      final LicenseCache cache = LicenseCache(
        licenseExpiresAt: future,
        lastVerifiedAt: now.subtract(const Duration(days: 4)),
      );
      expect(cache.hasValidLicenseAt(now), isTrue);
      expect(
        decideLicenseGate(hasToken: true, cache: cache, now: now),
        LicenseGateAction.enterApp,
      );
    });

    testWidgets('② 无缓存 + 无网 → forceVerify，verify 结局为 network',
        (WidgetTester tester) async {
      final BuildContext context = await pumpGateContext(tester);
      expect(
        decideLicenseGate(
          hasToken: true,
          cache: const LicenseCache(),
          now: now,
        ),
        LicenseGateAction.forceVerify,
      );
      final http.Client client = MockClient((http.Request request) async {
        throw const SocketException('offline');
      });
      final LicenseVerifyOutcome outcome = await verifyLicenseWithRetry(
        context,
        token: 'tk_x',
        deviceId: 'dev-1',
        deviceName: 'test',
        httpClient: client,
      );
      expect(outcome.kind, LicenseVerifyOutcomeKind.network);
    });

    testWidgets('③ /me 成功 → settleIdentity 真实落盘 current_user_id',
        (WidgetTester tester) async {
      final BuildContext context = await pumpGateContext(tester);
      final http.Client client = mockGateClient(
        verifyBody: verifyOkBody,
        verifyStatus: 200,
        meBody: '{"id":"real-user-42","display_name":"真人"}',
        meStatus: 200,
      );
      final LicenseVerifyOutcome outcome = await verifyLicenseWithRetry(
        context,
        token: 'tk_x',
        deviceId: 'dev-1',
        deviceName: 'test',
        settleIdentity: settleIdentityFromProfile,
        httpClient: client,
      );
      expect(outcome.kind, LicenseVerifyOutcomeKind.verified);
      expect(kDemoUserId, 'real-user-42');
      final SharedPreferences prefs = await SharedPreferences.getInstance();
      expect(prefs.getString(kCurrentUserIdPrefsKey), 'real-user-42');
      final LicenseCache cache = await readLicenseCache();
      expect(cache.lastVerifiedAt, isNotNull);
      expect(cache.licenseExpiresAt, DateTime.utc(2027, 1, 1));
    });

    testWidgets('④a /me 401 → id 不污染，许可缓存照常写入（5 天窗口不误清）',
        (WidgetTester tester) async {
      final BuildContext context = await pumpGateContext(tester);
      setCurrentUserId('original-user');
      final http.Client client = mockGateClient(
        verifyBody: verifyOkBody,
        verifyStatus: 200,
        meBody: '{}',
        meStatus: 401,
      );
      final LicenseVerifyOutcome outcome = await verifyLicenseWithRetry(
        context,
        token: 'tk_x',
        deviceId: 'dev-1',
        deviceName: 'test',
        settleIdentity: settleIdentityFromProfile,
        httpClient: client,
      );
      expect(outcome.kind, LicenseVerifyOutcomeKind.verified);
      expect(kDemoUserId, 'original-user');
      final SharedPreferences prefs = await SharedPreferences.getInstance();
      expect(prefs.getString(kCurrentUserIdPrefsKey), isNull);
      final LicenseCache cache = await readLicenseCache();
      expect(cache.lastVerifiedAt, isNotNull);
      expect(cache.licenseExpiresAt, DateTime.utc(2027, 1, 1));
    });

    testWidgets('④b /me 缺 id → id 保持原值（空串不污染 kDemoUserId）',
        (WidgetTester tester) async {
      final BuildContext context = await pumpGateContext(tester);
      setCurrentUserId('original-user');
      final http.Client client = mockGateClient(
        verifyBody: verifyOkBody,
        verifyStatus: 200,
        meBody: '{"display_name":"没给 id"}',
        meStatus: 200,
      );
      final LicenseVerifyOutcome outcome = await verifyLicenseWithRetry(
        context,
        token: 'tk_x',
        deviceId: 'dev-1',
        deviceName: 'test',
        settleIdentity: settleIdentityFromProfile,
        httpClient: client,
      );
      expect(outcome.kind, LicenseVerifyOutcomeKind.verified);
      // /me 缺 id → UserProfile.fromJson 兜底 ''，settleIdentityFromProfile 显式判空 → 不写。
      expect(kDemoUserId, 'original-user');
      final SharedPreferences prefs = await SharedPreferences.getInstance();
      expect(prefs.getString(kCurrentUserIdPrefsKey), isNull);
    });

    test('④c settleIdentityFromProfile 空 id 直接不写盘（P0.5 生产防护）', () async {
      setCurrentUserId('original-user');
      await settleIdentityFromProfile(
        const UserProfile(id: '', nickname: null, displayName: '', maskedId: ''),
      );
      expect(kDemoUserId, 'original-user');
      final SharedPreferences prefs = await SharedPreferences.getInstance();
      expect(prefs.getString(kCurrentUserIdPrefsKey), isNull);
    });

    testWidgets('④d verify 网络失败 → kLicenseOfflineUntil 不被清掉',
        (WidgetTester tester) async {
      final BuildContext context = await pumpGateContext(tester);
      kLicenseOfflineUntil.value = future;
      final http.Client client = MockClient((http.Request request) async {
        throw const SocketException('offline');
      });
      final LicenseVerifyOutcome outcome = await verifyLicenseWithRetry(
        context,
        token: 'tk_x',
        deviceId: 'dev-1',
        deviceName: 'test',
        settleIdentity: settleIdentityFromProfile,
        httpClient: client,
      );
      expect(outcome.kind, LicenseVerifyOutcomeKind.network);
      expect(kLicenseOfflineUntil.value, future);
    });
  });
}
