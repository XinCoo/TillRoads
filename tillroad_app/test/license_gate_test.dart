// 验证门禁 / 许可时间 / 设备信息 的纯函数与缓存单测（m53225 C3/C4）。
//
// 不连网、不启 App：只测 decision 纯函数、prefs 缓存读写、device_id 生成稳定性。
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:tillroad_app/config/device_info.dart';
import 'package:tillroad_app/utils/license_cache.dart';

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
}
