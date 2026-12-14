// 练习抽题调试卡片（任务 m52673 B/C）。
//
// 纯展示 + 两个动作：复制全部文本、把卡片本身截图后写本地并弹系统分享。
// 不依赖任何新包：RepaintBoundary/Clipboard 是 Flutter 内置，share_plus/path
// 工程里已有。截图失败（例如测试环境没有渲染表面）一律吞掉，不影响练习页。

import 'dart:async';
import 'dart:io';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/cupertino.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:path/path.dart' as p;
import 'package:share_plus/share_plus.dart';

import '../logging/app_logger.dart';
import '../storage/app_dirs.dart';
import '../theme/app_theme.dart';

class PracticeDebugCard extends StatefulWidget {
  const PracticeDebugCard({
    super.key,
    required this.text,
    this.onClose,
    this.autoCapture = false,
  });

  /// 已经拼好的全部调试文本（复制 / 日志 / 面板都用它）。
  final String text;

  final VoidCallback? onClose;

  /// 打开页面后自动生成一张截图存本地（不弹分享），路径写日志。
  final bool autoCapture;

  @override
  State<PracticeDebugCard> createState() => _PracticeDebugCardState();
}

class _PracticeDebugCardState extends State<PracticeDebugCard> {
  final GlobalKey _boundaryKey = GlobalKey();
  bool _capturedOnOpen = false;
  bool _expanded = true; // B2：折叠状态只存 State，默认展开，不持久化。
  String? _actionHint;

  @override
  void initState() {
    super.initState();
    if (widget.autoCapture) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted || _capturedOnOpen) return;
        _capturedOnOpen = true;
        unawaited(_captureToFile(share: false));
      });
    }
  }

  Future<void> _copy() async {
    try {
      await Clipboard.setData(ClipboardData(text: widget.text));
      if (!mounted) return;
      setState(() => _actionHint = '已复制到剪贴板');
    } catch (e) {
      if (!mounted) return;
      setState(() => _actionHint = '复制失败：$e');
    }
  }

  /// 把这张卡片渲染成 PNG，写到应用 data 目录。
  /// [share] 为 true 时随后弹系统分享面板；false 用于打开页面时的自动留档。
  Future<void> _captureToFile({required bool share}) async {
    try {
      final RenderRepaintBoundary? boundary =
          _boundaryKey.currentContext?.findRenderObject()
              as RenderRepaintBoundary?;
      if (boundary == null) return;
      final ui.Image image = await boundary.toImage(pixelRatio: 2.0);
      final ByteData? byteData =
          await image.toByteData(format: ui.ImageByteFormat.png);
      if (byteData == null) return;
      final Uint8List bytes = byteData.buffer.asUint8List();

      final Directory? dir = await AppDirs.data();
      if (dir == null) {
        AppLogger.instance.info('DEBUG', '练习调试截图失败：拿不到 data 目录');
        return;
      }
      final String ts = _timestampNow();
      final String path = p.join(dir.path, 'debug-practice-$ts.png');
      await File(path).writeAsBytes(bytes, flush: true);
      AppLogger.instance.info('DEBUG', '练习调试截图已保存：$path');

      if (share) {
        await SharePlus.instance.share(
          ShareParams(
            files: <XFile>[XFile(path)],
            subject: '练习抽题调试信息',
            text: '练习抽题调试信息（$ts）',
          ),
        );
      }
      if (!mounted) return;
      setState(() => _actionHint = share ? '截图已生成' : '截图已留档');
    } catch (e) {
      AppLogger.instance.info('DEBUG', '练习调试截图失败：$e');
      if (!mounted) return;
      setState(() => _actionHint = '截图失败：$e');
    }
  }

  static String _timestampNow() {
    final DateTime n = DateTime.now();
    String two(int v) => v.toString().padLeft(2, '0');
    return '${n.year}${two(n.month)}${two(n.day)}-${two(n.hour)}${two(n.minute)}${two(n.second)}';
  }

  @override
  Widget build(BuildContext context) {
    return RepaintBoundary(
      key: _boundaryKey,
      child: Container(
        width: double.infinity,
        decoration: BoxDecoration(
          color: AppColors.card,
          borderRadius: BorderRadius.circular(12),
          border: Border.all(color: AppColors.separator),
        ),
        padding: const EdgeInsets.all(12),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: <Widget>[
            Row(
              children: <Widget>[
                Expanded(
                  child: GestureDetector(
                    behavior: HitTestBehavior.opaque,
                    onTap: () => setState(() => _expanded = !_expanded),
                    child: Row(
                      children: <Widget>[
                        Icon(
                          _expanded
                              ? CupertinoIcons.chevron_down
                              : CupertinoIcons.chevron_right,
                          size: 16,
                          color: AppColors.tertiaryLabel,
                        ),
                        const SizedBox(width: 6),
                        const Expanded(
                          child: Text(
                            '调试信息（练习抽题）',
                            style: TextStyle(
                              fontFamily: kFontFamily,
                              fontSize: 14,
                              fontWeight: FontWeight.w600,
                              color: AppColors.label,
                            ),
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
                // B3：折叠时隐藏「复制 / 保存截图」，只留标题与关闭按钮。
                if (_expanded) ...<Widget>[
                  CupertinoButton(
                    padding: const EdgeInsets.symmetric(horizontal: 6),
                    minimumSize: Size.zero,
                    onPressed: _copy,
                    child: const Text(
                      '复制',
                      style: TextStyle(fontFamily: kFontFamily, fontSize: 13),
                    ),
                  ),
                  CupertinoButton(
                    padding: const EdgeInsets.symmetric(horizontal: 6),
                    minimumSize: Size.zero,
                    onPressed: () => unawaited(_captureToFile(share: true)),
                    child: const Text(
                      '保存截图',
                      style: TextStyle(fontFamily: kFontFamily, fontSize: 13),
                    ),
                  ),
                ],
                if (widget.onClose != null)
                  CupertinoButton(
                    padding: const EdgeInsets.symmetric(horizontal: 6),
                    minimumSize: Size.zero,
                    onPressed: widget.onClose,
                    child: const Icon(CupertinoIcons.xmark, size: 16),
                  ),
              ],
            ),
            // B1：折叠时只显示标题行，不显示数据内容。
            if (_expanded) ...<Widget>[
              const SizedBox(height: 8),
              Container(
                width: double.infinity,
                padding: const EdgeInsets.all(10),
                decoration: BoxDecoration(
                  color: const Color(0xFFF2F2F7),
                  borderRadius: BorderRadius.circular(8),
                ),
                // 纯 Cupertino 工程不挂 Material 祖先，SelectableText 在此会
                // 缺 DefaultSelectionStyle；用普通 Text，复制走上面的按钮。
                child: Text(
                  widget.text,
                  style: const TextStyle(
                    fontFamily: 'ui-monospace, SFMono-Regular, Menlo, monospace',
                    fontSize: 10,
                    height: 1.35,
                    color: AppColors.label,
                  ),
                ),
              ),
              if (_actionHint != null) ...<Widget>[
                const SizedBox(height: 6),
                Text(
                  _actionHint!,
                  style: const TextStyle(
                    fontFamily: kFontFamily,
                    fontSize: 11,
                    color: AppColors.tertiaryLabel,
                  ),
                ),
              ],
            ],
          ],
        ),
      ),
    );
  }
}
