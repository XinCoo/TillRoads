import 'package:flutter/cupertino.dart';

import '../api/user_api.dart' show UserApi, UserProfile;
import '../config/api_config.dart';
import '../logging/app_logger.dart';
import '../utils/license_cache.dart' show clearLicenseCache;

class ApiTokenPage extends StatefulWidget {
  const ApiTokenPage({required this.onSaved, super.key});

  final VoidCallback onSaved;

  @override
  State<ApiTokenPage> createState() => _ApiTokenPageState();
}

class _ApiTokenPageState extends State<ApiTokenPage> {
  final TextEditingController _controller = TextEditingController();
  bool _saving = false;

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  Future<void> _save() async {
    final token = _controller.text.trim();
    if (token.isEmpty) {
      setState(() {});
      return;
    }
    setState(() => _saving = true);
    await saveApiToken(token);
    // m61546：切 token 后 kDemoUserId 必须跟着换成新账号的 user id，
    // 否则本地 subjects JOIN exam_profiles 的 p.user_id = kDemoUserId
    // 查不到数据（首次输入 token 时此前只有进「我的」页才更新）。
    try {
      final UserProfile profile = await UserApi.fetchMeWithToken(token);
      await persistCurrentUserId(profile.id);
    } catch (e) {
      AppLogger.instance.warn(
        'LOCAL',
        '保存 Token 后读取 /me 失败（沿用当前用户 id）：$e',
      );
    }
    // m53225 C3：新输入（或重新输入）的 Token 对应的可能是另一个账号，
    // 上一个 Token 留下的许可缓存 / 验证时间不再可信 —— 清掉，让门禁对本
    // Token 强制走一次 POST /auth/verify。device_id 不动（设备身份不随账号变）。
    await clearLicenseCache();
    if (!mounted) return;
    widget.onSaved();
  }

  @override
  Widget build(BuildContext context) {
    return CupertinoPageScaffold(
      navigationBar: const CupertinoNavigationBar(middle: Text('连接 TillRoads')),
      child: SafeArea(
        child: ListView(
          padding: const EdgeInsets.all(24),
          children: <Widget>[
            const SizedBox(height: 48),
            const Text(
              '输入 API Token',
              style: TextStyle(fontSize: 28, fontWeight: FontWeight.w700),
            ),
            const SizedBox(height: 12),
            const Text(
              'Token 仅保存在本机，用于访问 Railway API。也可以通过 API_TOKEN dart-define 预置。',
            ),
            const SizedBox(height: 28),
            CupertinoTextField(
              controller: _controller,
              obscureText: true,
              placeholder: 'API Token',
              padding: const EdgeInsets.all(16),
              onSubmitted: (_) => _save(),
            ),
            const SizedBox(height: 16),
            CupertinoButton.filled(
              onPressed: _saving ? null : _save,
              child: _saving
                  ? const CupertinoActivityIndicator()
                  : const Text('保存并继续'),
            ),
          ],
        ),
      ),
    );
  }
}
