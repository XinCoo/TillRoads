// 题库导入「预检」页（m23700 题库导入预检 + 批量决策；
// 本地优先改造：m42513 任务 C）。
//
// ── 这一页解决什么问题 ───────────────────────────────────────────────────
// 原来点「开始导入」就是把文件直接怼给后端，用户看不到这次到底会发生什么：
// 有多少道会新进库、多少道撞了库里已有的题（被静默跳过）、哪些条目根本
// 解析不出来。等看到结果页时，库已经被改（或没改）了，没有反悔的机会。
//
// 现在拆成两步：
//   1. 本页调 `previewImportLocally`（**不写库**）拿预检结果；
//   2. 用户看清「新题 N / 重复 M / 解析失败 K」并决定重复题怎么处理
//      （全部跳过 / 全部覆盖），点确认后 pop 回决策字符串；
//      真正的导入由 `QuestionImportPage._importLocally(duplicateAction)` 执行。
//
// ── 为什么预检也要改成在本地跑 ───────────────────────────────────────────
// 题目现在存在本机 SQLite 里，判重要跟**本地**题库里的 content_hash 比，
// 而不是跟云端库比。调云端预检会做两件错事：拿云端库判重（结论和本地导入
// 对不上），以及多一次网络往返（大文件还要 base64 再传一遍）。
// `previewImportLocally` 与 `importQuestionsLocally` 共用同一个 `_parseBytes`
// 和同一套 hash 口径，所以「预览说新增 3 道，正式导入就新增 3 道」是结构上
// 保证的，不是靠两套逻辑事后对齐。
//
// ── 为什么本页只吃字节、不读文件 ─────────────────────────────────────────
// `bytes` 由调用方（导入页）读一次后传进来，预检与导入共用同一份字节。
// 页面自己不碰文件系统，既好测，也不会出现「预检读到的文件和导入读到的
// 文件不是同一份」这种事。
//
// ── 为什么 pop 出去才导入 ────────────────────────────────────────────────
// 导入的四段进度（解析 → 查重 → 写入 → 完成）与结果页已经做在
// `question_import_page.dart` 里了。本页只管「看清单 + 做决定」，
// 不重复造一套进度 UI，也不搬结果页 —— 改动面最小，且两页职责清楚。
//
// ── 为什么不用 Material ──────────────────────────────────────────────────
// 整个工程是纯 Cupertino（无 Material 依赖）。`ExpansionTile`、`RadioListTile`
// 这些便利组件都在 Material 里，所以「重复处理」的单选行与「查看重复题目」
// 的展开列表都在这页里自己写。
import 'package:flutter/cupertino.dart';

import '../local/local.dart';
import '../theme/app_theme.dart';
import '../widgets/common.dart' show SectionHeader;

/// 导入预检页。
///
/// 参数就是「这次打算导入什么」的完整快照 —— 页面自己不读文件、不看全局状态，
/// 只把这份快照交给 `previewImportLocally`。
///
/// 为什么不再有可注入的 `api`：本地预检是「纯解析 + 本地库查询」，不涉及网络，
/// 要隔离的是 `LocalDb.instance`（由 `kLocalDbReady` 控制），不是 HTTP client。
class ImportPreviewPage extends StatefulWidget {
  const ImportPreviewPage({
    super.key,
    required this.filename,
    required this.bytes,
    this.subjectId,
    this.knowledgeNodeId,
    this.subjectMode = kImportSubjectModeFromFile,
    this.fileBytes = 0,
  });

  final String filename;

  /// 文件原始字节（**未**解压）。`.tillroad` 的解压由 `previewImportLocally`
  /// 内部的 `_parseBytes` 负责 —— 页面不要再 gunzip 一遍，否则预检与导入
  /// 看到的就不是同一份内容了。
  final List<int> bytes;

  final String? subjectId;
  final String? knowledgeNodeId;
  final String subjectMode;

  /// 文件大小（字节），只用于页头展示。
  final int fileBytes;

  @override
  State<ImportPreviewPage> createState() => _ImportPreviewPageState();
}

class _ImportPreviewPageState extends State<ImportPreviewPage> {
  bool _loading = true;
  String? _error;
  ImportLocalPreview? _result;

  /// 重复题的展开状态。
  bool _expanded = false;

  /// 用户选的重复处理决策：[kImportDuplicateSkip]（默认）/
  /// [kImportDuplicateOverwrite]。直接用导入模块的常量而不是裸字符串，
  /// 让「页面传出去的决策」与「导入模块认的值」在编译期就对得上。
  String _duplicateAction = kImportDuplicateSkip;

  @override
  void initState() {
    super.initState();
    _preview();
  }

  Future<void> _preview() async {
    setState(() {
      _loading = true;
      _error = null;
    });
    try {
      final ImportLocalPreview result = await previewImportLocally(
        filename: widget.filename,
        bytes: widget.bytes,
        subjectId: widget.subjectId,
        knowledgeNodeId: widget.knowledgeNodeId,
        subjectMode: widget.subjectMode,
      );
      if (!mounted) return;
      setState(() {
        _loading = false;
        // 本地预检把「文件本身读不出来」也收敛到 `error` 里（而不是抛异常）。
        // 这时没有有意义的技术堆栈，直接走错误态，别渲染一张全 0 的清单 ——
        // 全 0 会被读成「这份文件里没有题」，与「文件打不开」是两回事。
        if (result.error != null) {
          _error = _previewErrorMessage(result.error!);
        } else {
          _result = result;
          // 预检结果变了，展开状态与决策都回到默认，避免用户对着上一份清单
          // 做的选择被默默保留到这一次（尤其是重试之后）。
          _expanded = false;
          _duplicateAction = kImportDuplicateSkip;
        }
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _error = '预检失败：$e';
        _loading = false;
      });
    }
  }

  /// 把本地预检的 `error` 翻成人话。
  ///
  /// 与本地导入用的是同一批失败原因（解压 / 编码 / JSON 语法 / 空文件 /
  /// 库不可用），只是预检**不写库**，所以不存在「部分写入」这种歧义，
  /// 可以让用户直接点重试。
  ///
  /// 判断顺序：`JSON 顶层既不是数组…` 里也含「JSON」，先判具体形状。
  String _previewErrorMessage(String raw) {
    if (raw.contains('解压失败')) {
      return '这个 .tillroad 文件解压失败，可能已损坏。\n'
          '请重新导出一次，或直接用 JSON 文件导入。';
    }
    if (raw.contains('既不是数组') || raw.contains('没有可导入的题目')) {
      return '没从文件里切出任何题目。\n'
          '请确认文件里有题目数组，且每道题都带题干（stem / question 字段）。';
    }
    if (raw.contains('UTF-8')) {
      return '文件不是合法的 UTF-8 文本，请另存为 UTF-8 后再试。';
    }
    if (raw.contains('本地数据库不可用')) {
      final String? reason = kLocalDbUnavailableReason;
      return '本地题库不可用，无法预检。请重启 App 再试。\n'
          '原因：${reason ?? '本地数据库初始化失败'}';
    }
    if (raw.contains('JSON')) {
      return '$raw\n如果是题库提示词生成的 JSON，'
          '请确认它没有被聊天窗口截断（粘贴完整后再存文件）。';
    }
    return '预检失败：$raw';
  }

  void _confirm() {
    final ImportLocalPreview? result = _result;
    if (result == null) return;
    // 没有重复题时决策无所谓（导入模块收到 skip 也是同样的行为），
    // 统一回 [kImportDuplicateSkip]，调用方不必为此分支。
    final String decision =
        result.duplicateCount > 0 &&
                _duplicateAction == kImportDuplicateOverwrite
            ? kImportDuplicateOverwrite
            : kImportDuplicateSkip;
    Navigator.of(context).pop<String>(decision);
  }

  @override
  Widget build(BuildContext context) {
    return CupertinoPageScaffold(
      backgroundColor: AppColors.groupedBackground,
      // 注意：这里**必须**用 CustomScrollView + CupertinoSliverNavigationBar。
      // 用 `navigationBar:` 参数时导航栏会叠在内容上方，长列表会被遮住一截。
      child: CustomScrollView(
        physics: const BouncingScrollPhysics(
          parent: AlwaysScrollableScrollPhysics(),
        ),
        slivers: <Widget>[
          CupertinoSliverNavigationBar(
            previousPageTitle: '返回',
            largeTitle: const Text(
              '导入预检',
              style: TextStyle(
                fontFamily: kFontFamily,
                fontSize: 34,
                fontWeight: FontWeight.w700,
                color: AppColors.label,
              ),
            ),
          ),
          ..._buildBody(),
        ],
      ),
    );
  }

  List<Widget> _buildBody() {
    if (_loading) {
      return <Widget>[
        const SliverFillRemaining(
          hasScrollBody: false,
          child: Center(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: <Widget>[
                CupertinoActivityIndicator(radius: 12),
                SizedBox(height: 12),
                Text(
                  '正在预检文件…',
                  style: TextStyle(
                    fontFamily: kFontFamily,
                    fontSize: 15,
                    color: AppColors.secondaryLabel,
                  ),
                ),
              ],
            ),
          ),
        ),
      ];
    }

    final String? error = _error;
    if (error != null) {
      return <Widget>[
        SliverFillRemaining(
          hasScrollBody: false,
          child: Padding(
            padding: const EdgeInsets.all(AppSpacing.page),
            child: Column(
              mainAxisAlignment: MainAxisAlignment.center,
              children: <Widget>[
                const Icon(
                  CupertinoIcons.exclamationmark_triangle,
                  size: 40,
                  color: AppColors.dueSoon,
                ),
                const SizedBox(height: 12),
                Text(
                  error,
                  textAlign: TextAlign.center,
                  style: const TextStyle(
                    fontFamily: kFontFamily,
                    fontSize: 15,
                    height: 1.4,
                    color: AppColors.label,
                  ),
                ),
                const SizedBox(height: 20),
                SizedBox(
                  width: double.infinity,
                  child: CupertinoButton.filled(
                    onPressed: _preview,
                    child: const Text(
                      '重试',
                      style: TextStyle(
                        fontFamily: kFontFamily,
                        fontSize: 17,
                        color: CupertinoColors.white,
                      ),
                    ),
                  ),
                ),
                const SizedBox(height: 8),
                CupertinoButton(
                  onPressed: () => Navigator.of(context).pop<String>(),
                  child: const Text(
                    '返回',
                    style: TextStyle(
                      fontFamily: kFontFamily,
                      fontSize: 17,
                      color: AppColors.accent,
                    ),
                  ),
                ),
              ],
            ),
          ),
        ),
      ];
    }

    return _buildPreview(_result ?? const ImportLocalPreview());
  }

  List<Widget> _buildPreview(ImportLocalPreview result) {
    final bool hasDuplicates = result.duplicateCount > 0;
    final bool hasSubjects = result.subjectCounts.isNotEmpty;
    final bool hasUnmatched = result.unmatchedSubjects.isNotEmpty;
    return <Widget>[
      SliverPadding(
        padding: const EdgeInsets.fromLTRB(
          AppSpacing.page,
          AppSpacing.page,
          AppSpacing.page,
          32,
        ),
        sliver: SliverList(
          delegate: SliverChildListDelegate(<Widget>[
            _FileHeader(
              filename: widget.filename,
              fileBytes: widget.fileBytes,
            ),
            const SizedBox(height: AppSpacing.cardGap),
            _SummaryCard(result: result),
            // ── 科目匹配：文件里的科目名在本地题库里有没有同名科目 ──────────
            // 本地化之后新增的一段。匹配不到不会失败（题会归到兜底的
            // 「未分类」），但用户需要先知道，否则导完会在题库里到处找题。
            if (hasSubjects || hasUnmatched) ...<Widget>[
              const SizedBox(height: 16),
              const SectionHeader(text: '科目匹配'),
              _CardBox(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: <Widget>[
                    for (final ImportLocalSubjectCount s in result.subjectCounts)
                      _SubjectRow(
                        name: s.name.isEmpty
                            ? kImportFallbackSubjectName
                            : s.name,
                        count: s.count,
                        unmatched: result.unmatchedSubjects.contains(s.name),
                      ),
                    if (hasUnmatched) ...<Widget>[
                      const SizedBox(height: 8),
                      _NoticeCard(
                        icon: CupertinoIcons.info_circle,
                        color: AppColors.dueSoon,
                        text: '这些科目名在本地题库里没有同名科目：'
                            '${result.unmatchedSubjects.join('、')}。'
                            '对应的题会归入兜底的「$kImportFallbackSubjectName」，'
                            '导入后可在题库管理页批量移动。',
                      ),
                    ],
                  ],
                ),
              ),
            ],
            // ── 有重复题才需要「怎么处理重复」这一组 ───────────────────────
            if (hasDuplicates) ...<Widget>[
              const SizedBox(height: 16),
              const SectionHeader(text: '重复处理'),
              _CardBox(
                child: Column(
                  children: <Widget>[
                    _ChoiceRow(
                      selected: _duplicateAction == kImportDuplicateSkip,
                      title: '全部跳过',
                      subtitle: '库里已有的题保持原样，只导入新题。',
                      onTap: () => setState(
                        () => _duplicateAction = kImportDuplicateSkip,
                      ),
                    ),
                    // 纯 Cupertino 工程没有 Material 的 Divider，
                    // 用 0.5px 的 ColoredBox 画分隔线。
                    Container(
                      height: 0.5,
                      color: AppColors.separator,
                    ),
                    _ChoiceRow(
                      selected: _duplicateAction == kImportDuplicateOverwrite,
                      title: '全部覆盖',
                      subtitle: '用文件里的内容更新库里同题（题干、选项、答案都会被替换）。',
                      onTap: () => setState(
                        () => _duplicateAction = kImportDuplicateOverwrite,
                      ),
                    ),
                  ],
                ),
              ),
              if (_duplicateAction == kImportDuplicateOverwrite) ...<Widget>[
                const SizedBox(height: 8),
                const _NoticeCard(
                  icon: CupertinoIcons.arrow_counterclockwise,
                  color: AppColors.dueSoon,
                  text: '覆盖会改写库里已有的题，无法一键撤销。如果只是补新题，建议选「全部跳过」。',
                ),
              ],
              const SizedBox(height: 16),
              _DuplicatesSection(
                duplicates: result.duplicates,
                duplicateCount: result.duplicateCount,
                expanded: _expanded,
                onToggle: () => setState(() => _expanded = !_expanded),
              ),
            ],
            if (!hasDuplicates) ...<Widget>[
              const SizedBox(height: 16),
              _CardBox(
                child: Text(
                  result.isEmptyFile
                      ? '这份文件里没有解析出可用的题目。'
                      : '这份文件里的题目本地题库里都没有，会全部作为新题导入。',
                  style: const TextStyle(
                    fontFamily: kFontFamily,
                    fontSize: 14,
                    height: 1.5,
                    color: AppColors.secondaryLabel,
                  ),
                ),
              ),
            ],
            // ── 解析失败的条目：属于「这次不会导进去的部分」，单独告警 ────
            if (result.parseErrors.isNotEmpty) ...<Widget>[
              const SizedBox(height: 16),
              _ParseErrorCard(messages: result.parseErrors),
            ],
            const SizedBox(height: 24),
            _buildActions(result),
          ]),
        ),
      ),
    ];
  }

  Widget _buildActions(ImportLocalPreview result) {
    final String label;
    if (result.duplicateCount == 0) {
      label = '确认导入 ${result.newCount} 道新题';
    } else {
      final String action =
          _duplicateAction == kImportDuplicateOverwrite ? '覆盖' : '跳过';
      label = '确认导入 ${result.newCount} 道新题 + $action ${result.duplicateCount} 道重复';
    }
    // 一道题都不会进库时（新题 0、重复全部跳过）不给「确认导入」按钮 ——
    // 点了也是空转，容易让人以为导入了什么。这时只留「取消」。
    final bool willChangeAnything = result.newCount > 0 ||
        (result.duplicateCount > 0 &&
            _duplicateAction == kImportDuplicateOverwrite);

    return Column(
      children: <Widget>[
        SizedBox(
          width: double.infinity,
          child: CupertinoButton.filled(
            onPressed: willChangeAnything ? _confirm : null,
            child: Text(
              label,
              textAlign: TextAlign.center,
              style: const TextStyle(
                fontFamily: kFontFamily,
                fontSize: 16,
                color: CupertinoColors.white,
              ),
            ),
          ),
        ),
        const SizedBox(height: 8),
        CupertinoButton(
          onPressed: () => Navigator.of(context).pop<String>(),
          child: const Text(
            '取消',
            style: TextStyle(
              fontFamily: kFontFamily,
              fontSize: 17,
              color: AppColors.accent,
            ),
          ),
        ),
      ],
    );
  }

  /// 文件信息（名字 + 体积），让用户确认自己没选错文件。
  static String _sizeLabel(int bytes) {
    if (bytes <= 0) return '—';
    if (bytes < 1024) return '$bytes B';
    if (bytes < 1024 * 1024) {
      return '${(bytes / 1024).toStringAsFixed(1)} KB';
    }
    return '${(bytes / (1024 * 1024)).toStringAsFixed(1)} MB';
  }
}

/// 页头的文件信息行。
class _FileHeader extends StatelessWidget {
  const _FileHeader({required this.filename, required this.fileBytes});

  final String filename;
  final int fileBytes;

  @override
  Widget build(BuildContext context) {
    return Row(
      children: <Widget>[
        const Icon(
          CupertinoIcons.doc_text,
          size: 16,
          color: AppColors.secondaryLabel,
        ),
        const SizedBox(width: 6),
        Expanded(
          child: Text(
            filename,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: const TextStyle(
              fontFamily: kFontFamily,
              fontSize: 13,
              color: AppColors.secondaryLabel,
            ),
          ),
        ),
        const SizedBox(width: 8),
        Text(
          _ImportPreviewPageState._sizeLabel(fileBytes),
          style: const TextStyle(
            fontFamily: kFontFamily,
            fontSize: 13,
            color: AppColors.tertiaryLabel,
          ),
        ),
      ],
    );
  }
}

/// 「新题 N 道 · 重复 M 道」的汇总卡。
///
/// 数字用等宽数字（tabular figures）：切换数值时不会左右抖动 ——
/// 这页的数字是用户判断「要不要继续」的依据，得一眼看清。
///
/// 本地化后多显示「总题数」与「解析失败数」：云端时代这两个数只出现在结果页，
/// 用户在预检这一步根本不知道自己这个文件里一共多少道、有多少道救不回来。
class _SummaryCard extends StatelessWidget {
  const _SummaryCard({required this.result});

  final ImportLocalPreview result;

  @override
  Widget build(BuildContext context) {
    final bool hasParseErrors = result.parseErrors.isNotEmpty;
    return _CardBox(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          Row(
            children: <Widget>[
              _Stat(
                value: result.newCount,
                label: '道新题',
                color: AppColors.accent,
              ),
              const Padding(
                padding: EdgeInsets.symmetric(horizontal: 10),
                child: Text(
                  '·',
                  style: TextStyle(
                    fontFamily: kFontFamily,
                    fontSize: 18,
                    color: AppColors.tertiaryLabel,
                  ),
                ),
              ),
              _Stat(
                value: result.duplicateCount,
                label: '道重复',
                color: AppColors.dueSoon,
              ),
            ],
          ),
          const SizedBox(height: 8),
          Text(
            result.isEmptyFile
                ? '没能从这份文件里解析出任何题目。'
                : (result.duplicateCount > 0
                    ? '重复的题会和本地题库里已有的题对比，由你决定跳过还是覆盖。'
                    : '本地题库里没有这些题，导入后会全部作为新题入库。'),
            style: const TextStyle(
              fontFamily: kFontFamily,
              fontSize: 13,
              height: 1.5,
              color: AppColors.secondaryLabel,
            ),
          ),
          const SizedBox(height: 6),
          // 总题数与解析失败数放在同一行：它们回答「这份文件到底有多少道、
          // 有多少道进不来」，而上面两个大字回答「这次会怎么处理」。
          Text(
            hasParseErrors
                ? '文件里共 ${result.total} 道题，'
                    '其中 ${result.parseErrors.length} 道没能解析'
                : '文件里共 ${result.total} 道题',
            style: const TextStyle(
              fontFamily: kFontFamily,
              fontSize: 12,
              height: 1.5,
              color: AppColors.tertiaryLabel,
            ),
          ),
        ],
      ),
    );
  }
}

/// 一个科目名在本次导入里落到了哪里（科目名 + 题数）。
///
/// `unmatched == true` 用暖色标出来：这个科目名本地没有，题会落到兜底的
/// 「未分类」—— 这是用户在点「确认导入」前唯一能拦住它的机会。
class _SubjectRow extends StatelessWidget {
  const _SubjectRow({
    required this.name,
    required this.count,
    required this.unmatched,
  });

  final String name;
  final int count;
  final bool unmatched;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 4),
      child: Row(
        children: <Widget>[
          Expanded(
            child: Text(
              unmatched ? '$name（本地没有，将归入未分类）' : name,
              style: TextStyle(
                fontFamily: kFontFamily,
                fontSize: 14,
                height: 1.4,
                color: unmatched ? AppColors.dueSoon : AppColors.label,
              ),
            ),
          ),
          const SizedBox(width: 8),
          Text(
            '$count 道',
            style: const TextStyle(
              fontFamily: kFontFamily,
              fontSize: 14,
              fontWeight: FontWeight.w600,
              color: AppColors.secondaryLabel,
            ),
          ),
        ],
      ),
    );
  }
}

class _Stat extends StatelessWidget {
  const _Stat({required this.value, required this.label, required this.color});

  final int value;
  final String label;
  final Color color;

  @override
  Widget build(BuildContext context) {
    return Row(
      crossAxisAlignment: CrossAxisAlignment.baseline,
      textBaseline: TextBaseline.alphabetic,
      children: <Widget>[
        Text(
          '$value',
          style: TextStyle(
            fontFamily: kFontFamily,
            fontSize: 28,
            fontWeight: FontWeight.w700,
            color: color,
            fontFeatures: const <FontFeature>[FontFeature.tabularFigures()],
          ),
        ),
        const SizedBox(width: 4),
        Text(
          label,
          style: const TextStyle(
            fontFamily: kFontFamily,
            fontSize: 14,
            color: AppColors.secondaryLabel,
          ),
        ),
      ],
    );
  }
}

/// 单选行（自绘，工程不用 Material 的 RadioListTile）。
class _ChoiceRow extends StatelessWidget {
  const _ChoiceRow({
    required this.selected,
    required this.title,
    required this.subtitle,
    required this.onTap,
  });

  final bool selected;
  final String title;
  final String subtitle;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    return GestureDetector(
      behavior: HitTestBehavior.opaque,
      onTap: onTap,
      child: Padding(
        padding: const EdgeInsets.symmetric(vertical: 10),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: <Widget>[
            Icon(
              selected
                  ? CupertinoIcons.checkmark_circle_fill
                  : CupertinoIcons.circle,
              size: 22,
              color: selected ? AppColors.accent : AppColors.tertiaryLabel,
            ),
            const SizedBox(width: 10),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: <Widget>[
                  Text(
                    title,
                    style: const TextStyle(
                      fontFamily: kFontFamily,
                      fontSize: 15,
                      color: AppColors.label,
                    ),
                  ),
                  const SizedBox(height: 2),
                  Text(
                    subtitle,
                    style: const TextStyle(
                      fontFamily: kFontFamily,
                      fontSize: 12,
                      height: 1.4,
                      color: AppColors.secondaryLabel,
                    ),
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }
}

/// 「查看重复题目」的折叠区（自己实现，Material 的 ExpansionTile 不可用）。
class _DuplicatesSection extends StatelessWidget {
  const _DuplicatesSection({
    required this.duplicates,
    required this.duplicateCount,
    required this.expanded,
    required this.onToggle,
  });

  final List<ImportLocalDuplicate> duplicates;
  final int duplicateCount;
  final bool expanded;
  final VoidCallback onToggle;

  @override
  Widget build(BuildContext context) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: <Widget>[
        _CardBox(
          child: Column(
            children: <Widget>[
              GestureDetector(
                behavior: HitTestBehavior.opaque,
                onTap: onToggle,
                child: Row(
                  children: <Widget>[
                    const Icon(
                      CupertinoIcons.doc_on_doc,
                      size: 18,
                      color: AppColors.dueSoon,
                    ),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Text(
                        '查看重复题目（$duplicateCount）',
                        style: const TextStyle(
                          fontFamily: kFontFamily,
                          fontSize: 15,
                          color: AppColors.label,
                        ),
                      ),
                    ),
                    Icon(
                      expanded
                          ? CupertinoIcons.chevron_up
                          : CupertinoIcons.chevron_down,
                      size: 16,
                      color: AppColors.tertiaryLabel,
                    ),
                  ],
                ),
              ),
              if (expanded) ...<Widget>[
                const SizedBox(height: 4),
                for (int i = 0; i < duplicates.length; i++) ...<Widget>[
                  if (i > 0)
                    const Padding(
                      padding: EdgeInsets.symmetric(vertical: 8),
                      child: SizedBox(
                        height: 0.5,
                        child: ColoredBox(color: AppColors.separator),
                      ),
                    )
                  else
                    const SizedBox(height: 8),
                  _DuplicateItem(duplicate: duplicates[i], index: i + 1),
                ],
                // 明细条数少于总数说明模块只回了一部分明细
                // （上限见 `kImportMaxDuplicateDetails`），如实告诉用户，
                // 别让人以为「就这几条」。
                if (duplicates.length < duplicateCount) ...<Widget>[
                  const SizedBox(height: 8),
                  Text(
                    '只列出了前 ${duplicates.length} 条明细，共 $duplicateCount 道重复。',
                    style: const TextStyle(
                      fontFamily: kFontFamily,
                      fontSize: 12,
                      color: AppColors.tertiaryLabel,
                    ),
                  ),
                ],
              ],
            ],
          ),
        ),
      ],
    );
  }
}

/// 一条重复题：文件里的题干 + 命中原因。
///
/// 云端时代这里还能显示「与库里那道题的差异」（`diffLabel`）。本地判重的
/// 口径是 content_hash **完全相同**才算重复，天生没有「差在哪」可言，于是
/// 换成区分「文件内重复」与「题库已有」—— 前者换一份去重后的文件就能导进去，
/// 后者本来就在库里，两者的处理方式完全不同。
class _DuplicateItem extends StatelessWidget {
  const _DuplicateItem({required this.duplicate, required this.index});

  final ImportLocalDuplicate duplicate;
  final int index;

  @override
  Widget build(BuildContext context) {
    final ImportLocalDuplicate d = duplicate;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: <Widget>[
        Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: <Widget>[
            Text(
              '$index. ',
              style: const TextStyle(
                fontFamily: kFontFamily,
                fontSize: 13,
                height: 1.4,
                color: AppColors.secondaryLabel,
              ),
            ),
            Expanded(
              child: Text(
                // 题干是次要信息（用户主要看命中原因），所以用次要色。
                d.shortStem.isEmpty ? '（无题干）' : d.shortStem,
                style: const TextStyle(
                  fontFamily: kFontFamily,
                  fontSize: 13,
                  height: 1.4,
                  color: AppColors.secondaryLabel,
                ),
              ),
            ),
          ],
        ),
        const SizedBox(height: 3),
        Padding(
          padding: const EdgeInsets.only(left: 18),
          child: Text(
            // 「题库已有」才是真正的覆盖对象；「文件内重复」不是，
            // 见下面的说明行。
            d.reason,
            style: const TextStyle(
              fontFamily: kFontFamily,
              fontSize: 12,
              height: 1.4,
              color: AppColors.dueSoon,
            ),
          ),
        ),
        // 文件内互相重复、库里还没有时，没有「库里的那条」可覆盖 —— 必须说明，
        // 否则用户会以为「全部覆盖」能覆盖到一个库里并不存在的题。
        if (d.inFile) ...<Widget>[
          const SizedBox(height: 2),
          const Padding(
            padding: EdgeInsets.only(left: 18),
            child: Text(
              '与文件里前面的题重复（库里还没有这道题，选「覆盖」也不会改变什么）',
              style: TextStyle(
                fontFamily: kFontFamily,
                fontSize: 12,
                height: 1.4,
                color: AppColors.tertiaryLabel,
              ),
            ),
          ),
        ],
      ],
    );
  }
}

/// 解析失败条目的告警卡（黄色系）。
class _ParseErrorCard extends StatelessWidget {
  const _ParseErrorCard({required this.messages});

  final List<String> messages;

  @override
  Widget build(BuildContext context) {
    return _CardBox(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          Row(
            children: <Widget>[
              const Icon(
                CupertinoIcons.exclamationmark_triangle_fill,
                size: 18,
                color: AppColors.dueSoon,
              ),
              const SizedBox(width: 8),
              Expanded(
                // 条数写实数：原来这里是个写死的占位串，用户看到
                // 「有 条目没能解析」既不知道数量，也不知道是不是全丢。
                child: Text(
                  '有 ${messages.length} 个条目没能解析（这些条目不会导入）',
                  style: const TextStyle(
                    fontFamily: kFontFamily,
                    fontSize: 15,
                    color: AppColors.label,
                  ),
                ),
              ),
            ],
          ),
          const SizedBox(height: 8),
          for (final String message in messages)
            Padding(
              padding: const EdgeInsets.only(bottom: 4),
              child: Text(
                '· $message',
                style: const TextStyle(
                  fontFamily: kFontFamily,
                  fontSize: 13,
                  height: 1.45,
                  color: AppColors.dueSoon,
                ),
              ),
            ),
        ],
      ),
    );
  }
}

/// 提示行（带图标的浅色说明）。
class _NoticeCard extends StatelessWidget {
  const _NoticeCard({
    required this.icon,
    required this.color,
    required this.text,
  });

  final IconData icon;
  final Color color;
  final String text;

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
      decoration: BoxDecoration(
        color: color.withValues(alpha: 0.1),
        borderRadius: BorderRadius.circular(AppRadii.chip),
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          Icon(icon, size: 16, color: color),
          const SizedBox(width: 8),
          Expanded(
            child: Text(
              text,
              style: const TextStyle(
                fontFamily: kFontFamily,
                fontSize: 12,
                height: 1.45,
                color: AppColors.secondaryLabel,
              ),
            ),
          ),
        ],
      ),
    );
  }
}

/// 白底圆角卡（与导入页的 `_CardBox` 视觉一致；私有类不可跨文件复用，故重写）。
class _CardBox extends StatelessWidget {
  const _CardBox({required this.child});

  final Widget child;

  @override
  Widget build(BuildContext context) {
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.all(AppSpacing.cardPadding),
      decoration: BoxDecoration(
        color: AppColors.card,
        borderRadius: BorderRadius.circular(AppRadii.card),
      ),
      child: child,
    );
  }
}
