import 'package:flutter/cupertino.dart';

import '../config/api_config.dart';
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
    // 任务 P0.5：只写盘，不再在这里拉 GET /me——旧代码 saveApiToken 之后
    // 立刻 fetchMeWithToken，那是启动验证之外的**第二次云请求**（P0.4 要消灭
    // 的「多打一刀」）。身份与许可统一由门禁结算：onSaved → ApiTokenGate
    // 重新决策；token 有未过期的许可缓存 → enterApp（后台静默续验顺带结算
    // 身份）；无缓存 → LicenseVerifyPage（verify 与 /me 并行，成功回调里写
    // current_user_id）。
    await saveApiToken(token);
    // m53225 C3：新输入（或重新输入）的 Token 对应的可能是另一个账号，
    // 上一个 Token 留下的许可缓存 / 验证时间不再可信 —— 清掉，让门禁对本
    // Token 强制走一次 POST /auth/verify（verify 成功回调顺带结算身份）。
    // device_id 不动（设备身份不随账号变）。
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
