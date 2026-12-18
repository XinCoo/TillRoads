// 题目导入页（m17431；本地优先改造：m42513 任务 C）。
//
// ── 流程 ────────────────────────────────────────────────────────────────
// 选文件 → 选科目（from_file 模式下可选，只当兜底）→ 选考点（可选）→ 预检 →
// 本地解析并写库 → 看结果
//
// ── 为什么不再 base64 上传 ──────────────────────────────────────────────
// 改造前：前端把文件读成 base64 → `POST /questions/import`。题只进了云端库，
// 本地 `questions` 表还是空的；而题库页读的是本地库，于是「导入成功但题库页
// 看不到题」。这是本地优先改造要把这条链路换掉的原因。
// 现在：文件原始字节直接交给 `importQuestionsLocally`（lib/local/local_import.dart），
// 解压 / 解码 / 切题归一化 / content_hash 判重 / 单事务写入全在本机完成。
// 顺带省掉两笔开销：base64 会让体积膨胀约三成，以及那几百毫秒到几秒的编码时间。
//
// ── .tillroad 的解压放在哪 ──────────────────────────────────────────────
// 在 `local_import.dart` 的 `_parseBytes` 里（`dart:io` 的 `gzip.decode`）。
// 页面**不要**自己再 gunzip 一遍：两处解压会让「预检说新增 3 道、导入却说
// 解析失败」这种不一致成为可能，而预检与导入必须看同一份字节。
//
// ── file_picker 13 的 API 形状（与 8.x 不同，别照老写法抄）──────────────
//   · 入口是静态方法 `FilePicker.pickFiles(...)`，**没有** `.platform`；
//   · 返回值直接是 `List<PlatformFile>`，**没有** `FilePickerResult` 外壳；
//   · `PlatformFile` 没有 `size` 字段，用 `await file.length()` 拿字节数；
//   · 读内容用 `await file.readAsBytes()`（不需要 dart:io 的 File）。
//
// ── 前端先做的校验（比解析器更早）──────────────────────────────────────
// 单文件上限 10MB：本地导入不联网，但 10MB JSON 解成对象树后占的内存远不止
// 10MB，先在选文件时就拦住，用户不用等到解析到一半才 OOM。
//
// ── 判重不是错误 ────────────────────────────────────────────────────────
// `duplicates` 表示「这道题你之前导过」（同一 content_hash）。本地导入不会
// 重复入库，这是正常结果，要展示出来让用户核对，不能当成失败。
import 'package:file_picker/file_picker.dart';
import 'package:flutter/cupertino.dart';

import '../config/api_config.dart';
import '../local/local.dart';
import '../theme/app_theme.dart';
import '../widgets/common.dart' show SectionHeader;
import 'import_preview_page.dart';

/// 单文件体积上限（与云端时期同口径，用户不用改习惯）。
///
/// 本地导入不联网，但解析要把整份 JSON 变成对象树：10MB 的文件在内存里
/// 轻松占几十 MB。保留这条上限，是为了让「导入页拦下来」早于「解析时 OOM」。
const int kMaxImportBytes = 10 * 1024 * 1024;

/// 「大文件」阈值：超过这个体积就提前提醒用户拆分。
/// 本地导入不联网，提醒的理由从「等上传」变成「解析要整份读进内存」。
const int kLargeImportBytes = 2 * 1024 * 1024;

/// 结果页「科目归属」每一行的展示文案（任务 P0.3 / T4）。
///
/// 三种状态必须肉眼可分，不能混为一谈：
///   · `subjectId` 为 null / 空 → 「未归属（N）」：这些题按科目筛题时永远
///     抽不到，是导入链路的 bug 症状，必须与「未分类」明确区分；
///   · 名字为空但落在真实科目上 → 「未分类」（kImportFallbackSubjectName）：
///     这是可查询的真实科目行，用户能到题库管理页搬题；
///   · 正常科目 → 名字，本次新建的追加「（本次新建）」。
///
/// 抽成顶层纯函数，使 test/local_import_test.dart 能直接断言文案边界，
/// 不必 pump 整个结果页 Widget 树。
String importSubjectRowLabel(ImportLocalSubjectCount s) {
  if (s.subjectId == null || s.subjectId!.isEmpty) {
    return '未归属（${s.count}）';
  }
  if (s.name.isEmpty) return kImportFallbackSubjectName;
  return s.created ? '${s.name}（本次新建）' : s.name;
}

/// 支持的文件类型（产品入口白名单）。
///
/// ★ m36083 任务 A：入口收敛为 **只有两种**：
///   - `.json`   —— 按 `docs/question-recognition-prompt.md` 生成的题库（每题带 subject / node）；
///   - `.tillroad` —— App 自己导出的包（JSON + gzip）。
///
/// 为什么把 md / txt / csv / pdf / xlsx 从**前端入口**移除：
///   纯文本切题拿不到每题的 subject / node，导入后只能全部堆在一个科目下，
///   正是用户反馈「导入完还要手动搬题」的根源。后端解析函数一个没删（硬约束），
///   只是不再从 UI 开放；将来要恢复只需把扩展名加回这个常量。
const List<String> kSupportedExtensions = <String>[
  'json',
  // 题库导出包（.tillroad）：导出与导入同源，后端 extract.mjs 看 gzip 字节头解压。
  'tillroad',
];

/// 选错格式时的统一提示（A2 / A3 文案也用它，避免三处各写一份）。
const String kSupportedFormatHint = '当前仅支持 JSON 和 .tillroad 格式';

/// 科目归属模式（与后端 `POST /questions/import` 的 `subject_mode` 同值）。
///
/// [kSubjectModeFromFile]：按文件里每题自带的 `subject` 文本匹配科目、
/// 按 `node` 文本匹配或创建考点；请求里的 `subject_id` 只当兜底科目。
/// [kSubjectModeUniform]：现有行为 —— 所有题都进请求里的 `subject_id`。
const String kSubjectModeFromFile = 'from_file';
const String kSubjectModeUniform = 'uniform';

// 导入进度分四段：解析 → 查重 → 写入 → 完成。
//
// 后端时代这里是个两段枚举（本地编码 / 服务端处理）：`POST /questions/import`
// 是一次性同步接口，没有 job id 也没有进度查询端点，百分比根本拿不到。
// 现在解析、判重、写入都在本机做，`importQuestionsLocally` 的 `onProgress`
// 会按 `ImportLocalPhase` 回调，页面直接吃这个回调画进度条。
// 文案与计数留在 `ImportLocalProgress.label` 里（跟阶段定义一起演进），
// 页面不另维护一套措辞，免得改一处漏一处。
class QuestionImportPage extends StatefulWidget {
  const QuestionImportPage({super.key});

  @override
  State<QuestionImportPage> createState() => _QuestionImportPageState();
}

class _QuestionImportPageState extends State<QuestionImportPage> {
  // 本地优先：这一页不再持有任何 API client。档案 / 科目 / 考点都读本地库，
  // 导入直接写本地库。原来那个 60s 超时的 client 是给 `POST /questions/import`
  // 用的（Neon 冷启动实测 20s+），本地导入没有网络这一段，超时概念一并去掉。

  /// 已选文件。
  PlatformFile? _file;

  /// 文件大小（字节）。
  int _fileBytes = 0;

  /// 考试档案列表（用于选科目）。
  List<Map<String, Object?>> _profiles = const <Map<String, Object?>>[];

  /// 选中的科目 id。
  String? _subjectId;

  /// 科目归属模式（对应后端 `subject_mode`）。
  ///
  /// 默认 [kSubjectModeFromFile]：题目自带的科目文本说了算，
  /// 用户选的 `_subjectId` 降级成「文件里没写科目名」时的兜底科目。
  String _subjectMode = kSubjectModeFromFile;

  bool get _isFromFile => _subjectMode == kSubjectModeFromFile;

  /// 选中的考点 id（可空）。
  String? _knowledgeNodeId;

  /// 当前科目的考点列表。
  List<Map<String, Object?>> _knowledgeNodes = const <Map<String, Object?>>[];

  bool _loadingOptions = true;
  bool _uploading = false;

  /// 本地导入结果（`null` = 还在表单态）。类型从云端 `ImportResult` 换成
  /// `ImportLocalResult`：字段口径跟着本地实现走（added / duplicated /
  /// overwritten / failed / subjectMatches / createdNodePaths）。
  ImportLocalResult? _result;
  String? _error;

  /// 当前进度帧（`null` = 已开始但还没收到第一帧：读文件字节的那一小段）。
  ///
  /// 只保留最新一帧就够：进度条回答的是「此刻在哪一步」，不是历史。
  ImportLocalProgress? _progress;

  @override
  void initState() {
    super.initState();
    _loadOptions();
  }

  Future<void> _loadOptions() async {
    // 档案读本地库，而不去打 `GET /exam-profiles`：导入写的是本地 `subjects`，
    // 界面必须选本地科目 —— 否则「统一指定」选出来的云端科目 id 在本地表里
    // 根本不存在，题目会挂到一个查不到的 id 上。
    try {
      final List<Map<String, Object?>> profiles = await loadExamProfiles(
        kDemoUserId,
      );
      if (!mounted) return;
      setState(() {
        _profiles = profiles;
        _loadingOptions = false;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        // 本地库不可用时读档案本身就会抛：把原因如实说清楚。此时
        // `kLocalDbReady == false` 还会让「开始导入」按钮禁用（见 `_buildForm`）。
        _error = kLocalDbReady ? '考试档案加载失败：$e' : _localUnavailableMessage;
        _loadingOptions = false;
      });
    }
  }

  /// 本地库不可用时的统一提示。
  ///
  /// 为什么要带 [kLocalDbUnavailableReason]：「本地库不可用」这几个字没有
  /// 排查价值 —— 磁盘满 / 文件损坏 / 迁移异常都会落到这里，具体原因才是
  /// 开发者要的第一手信息。
  ///
  /// 为什么强调「不会退回云端」：这是用户最容易误解的地方。退回云端会显示
  /// 「导入成功」，但题库页读的是本地库，用户依然一道新题都看不到，
  /// 于是反复重导、反复「成功」，比直接报错糟糕得多。
  String get _localUnavailableMessage {
    final String? reason = kLocalDbUnavailableReason;
    return '本地题库不可用，暂时无法导入题目。请重启 App 再试；'
        '如果一直失败，请把下面的原因告诉开发者：\n'
        '${reason ?? '本地数据库初始化失败'}\n'
        '（题目存在本机 SQLite 里。本地库不可用时不会自动退回云端导入 —— '
        '那样会显示「导入成功」，但题库页读的是本地库，你依然看不到题。）';
  }

  /// 选择要导入的文件。
  ///
  /// [anyFile] = true 时用 `FileType.any`（系统文件选择器不做 MIME 过滤），
  /// 选完再按扩展名自己判 —— m18680 C2：Android 上 `FileType.custom` 是靠
  /// MIME type 过滤的，`.md` 的 `text/markdown` 在部分 ROM 里没注册，
  /// 文件会变灰选不到。两级兜底：默认按扩展名过滤（体验好），
  /// 选不到时用户可以点「所有文件」绕过系统过滤。
  Future<void> _pickFile({bool anyFile = false}) async {
    try {
      final List<PlatformFile> picked = await FilePicker.pickFiles(
        type: anyFile ? FileType.any : FileType.custom,
        allowedExtensions: anyFile ? null : kSupportedExtensions,
      );
      if (picked.isEmpty) return;
      final PlatformFile file = picked.first;

      // 「所有文件」模式下系统不过滤，这里必须自己拦：
      // 否则用户选了 .docx 会一路传到后端才拿到 415，白等一次上传。
      if (anyFile && !_isSupportedFilename(file.name)) {
        setState(() {
          _error =
              '不支持的格式（${_extOf(file.name)}）。$kSupportedFormatHint，'
              '请重新选择文件。';
        });
        return;
      }

      // file_picker 13 没有 size 字段，要用 length() 读字节数。
      final int? size = await file.length();

      // 先校验大小，别让用户等到解析到一半才 OOM：本地导入不联网，
      // 但 10MB JSON 解成对象树后占的内存远不止 10MB（这条上限与云端时期
      // 同口径，用户不用改习惯）。
      if (size != null && size > kMaxImportBytes) {
        setState(() {
          _error =
              '文件太大（${(size / (1024 * 1024)).toStringAsFixed(1)}MB），'
              '单个文件不能超过 10MB，请拆分成多份再导入。';
        });
        return;
      }

      setState(() {
        _file = file;
        _fileBytes = size ?? 0;
        _error = null;
        _result = null;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() => _error = '选择文件失败：$e');
    }
  }

  /// 文件后缀（含点，小写）。没有后缀时返回「无后缀」。
  String _extOf(String filename) {
    final int dot = filename.lastIndexOf('.');
    if (dot <= 0 || dot == filename.length - 1) return '无后缀';
    return filename.substring(dot).toLowerCase();
  }

  /// 扩展名是否在支持列表里（与后端 extract.mjs 的 EXT_KINDS 同口径）。
  bool _isSupportedFilename(String filename) {
    final String ext = _extOf(filename);
    if (ext == '无后缀') return false;
    return kSupportedExtensions.contains(ext.substring(1));
  }

  /// 选科目 → 拉该科目的考点（考点是可选的，不选也能导）。
  Future<void> _pickSubject(String subjectId) async {
    setState(() {
      _subjectId = subjectId;
      _knowledgeNodeId = null;
      _knowledgeNodes = const <Map<String, Object?>>[];
    });
    try {
      // 考点读本地表，理由同档案：云端考点 id 在本地 `knowledge_nodes` 里
      // 不存在，「统一指定 + 指定考点」会把题挂到一个查不到的 id 上。
      final List<Map<String, Object?>> nodes = await loadKnowledgeNodes(
        subjectId,
      );
      if (!mounted) return;
      setState(() => _knowledgeNodes = nodes);
    } catch (_) {
      // 考点拉不到不阻塞导入（考点是可选的）。
    }
  }

  /// 切换科目归属模式。
  ///
  /// 切回「统一指定」时如果用户之前已经选过科目、且考点列表为空，
  /// 重新拉一次考点（否则「3. 选择考点」卡片不会出现）。
  void _setSubjectMode(String mode) {
    if (mode == _subjectMode) return;
    setState(() {
      _subjectMode = mode;
      _error = null;
    });
    final String? subjectId = _subjectId;
    if (!_isFromFile &&
        subjectId != null &&
        subjectId.isNotEmpty &&
        _knowledgeNodes.isEmpty) {
      _pickSubject(subjectId);
    }
  }

  /// 读文件字节 → 预检 → 用户决策 → 真正导入。
  ///
  /// 为什么先把字节读进内存再往下传：预检与导入必须看**同一份字节**
  /// （预检说「新增 3 道」，导入就该新增 3 道）。读两遍文件在 Android 上还会
  /// 依赖 URI 的临时权限是否仍然有效，没必要冒这个险。
  ///
  /// 预检页 pop 回来的是决策字符串（[kImportDuplicateSkip] /
  /// [kImportDuplicateOverwrite]），**null 表示用户取消**（什么都不做）。
  Future<void> _openPreview() async {
    final PlatformFile? file = _file;
    if (file == null) {
      setState(() => _error = '请先选择要导入的文件。');
      return;
    }
    final String? subjectId = _subjectId;
    // uniform 模式必须有科目（否则本地没有归属可写）；from_file 模式
    // 允许不选（文件里没写科目名时归到兜底的「未分类」）。
    if (!_isFromFile && (subjectId == null || subjectId.isEmpty)) {
      setState(() => _error = '请选择题目所属的科目。');
      return;
    }
    // 本地库不可用就别往下走：预检与导入都只能靠本地库，没有云端兜底。
    if (!kLocalDbReady) {
      setState(() => _error = _localUnavailableMessage);
      return;
    }

    setState(() {
      _uploading = true;
      _error = null;
      _result = null;
      _progress = null;
    });
    List<int> bytes;
    try {
      bytes = await file.readAsBytes();
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _error = '文件内容读取失败：$e';
        _uploading = false;
      });
      return;
    }
    if (!mounted) return;
    // 字节已读完：接下来是预检页自己的加载态，本页进度条先收起，
    // 免得两个加载态同时转圈，用户分不清哪个还没结束。
    setState(() => _uploading = false);

    final String? decision = await Navigator.of(context).push<String>(
      appRoute<String>(
        context,
        ImportPreviewPage(
          filename: file.name,
          bytes: bytes,
          fileBytes: _fileBytes,
          subjectId: subjectId,
          // from_file 模式下考点由文件里的 node 决定，不再传界面选的考点。
          knowledgeNodeId: _isFromFile ? null : _knowledgeNodeId,
          subjectMode: _subjectMode,
        ),
      ),
    );
    if (!mounted || decision == null) return;
    // 决策带回来了 —— 直接写本地库（字节已在手，不再读第二遍文件）。
    await _importLocally(duplicateAction: decision, bytes: bytes);
  }

  /// 真正导入：本地解析 + 本地判重 + 单事务写入本地 SQLite。**不联网**。
  ///
  /// [duplicateAction] 是预检页带回来的决策，映射到
  /// [kImportDuplicateSkip] / [kImportDuplicateOverwrite]。这里刻意再比对一次
  /// 而不是直接透传：页面只认这两个值，传进来别的东西一律按「跳过」处理
  /// （跳过永远不会破坏库里已有数据，是安全的默认）。
  Future<void> _importLocally({
    String duplicateAction = kImportDuplicateSkip,
    List<int>? bytes,
  }) async {
    final PlatformFile? file = _file;
    if (file == null) {
      setState(() => _error = '请先选择要导入的文件。');
      return;
    }
    final String? subjectId = _subjectId;
    if (!_isFromFile && (subjectId == null || subjectId.isEmpty)) {
      setState(() => _error = '请选择题目所属的科目。');
      return;
    }
    // 双保险：模块内部也会拦（返回 error），但页面先拦一次，
    // 用户不必等一次无效的进度闪烁才看到提示。
    if (!kLocalDbReady) {
      setState(() => _error = _localUnavailableMessage);
      return;
    }

    setState(() {
      _uploading = true;
      _error = null;
      _result = null;
      _progress = null;
    });

    try {
      final List<int> data = bytes ?? await file.readAsBytes();
      if (!mounted) return;
      final ImportLocalResult result = await importQuestionsLocally(
        filename: file.name,
        bytes: data,
        subjectId: subjectId,
        // from_file 模式下考点由文件里的 node 决定，不再传界面选的考点。
        knowledgeNodeId: _isFromFile ? null : _knowledgeNodeId,
        subjectMode: _subjectMode == kSubjectModeUniform
            ? kImportSubjectModeUniform
            : kImportSubjectModeFromFile,
        duplicateAction: duplicateAction == kImportDuplicateOverwrite
            ? kImportDuplicateOverwrite
            : kImportDuplicateSkip,
        // 四段进度（解析 / 查重 / 写入 / 完成）全靠这个回调驱动。
        // `setState` 前先查 mounted：导入可能跨页面返回（用户中途按返回键），
        // 这时回调仍会来，但 State 已经卸载了。
        onProgress: (ImportLocalProgress p) {
          if (!mounted) return;
          setState(() => _progress = p);
        },
      );
      if (!mounted) return;
      setState(() {
        _uploading = false;
        _progress = null;
        if (result.error != null) {
          // 模块把「解压失败 / JSON 语法错 / 库不可用 / 写入异常」全收敛到
          // `error`。这时**不能**进结果页：结果页会拿全 0 的计数假装成功。
          _error = _importErrorMessage(result.error!);
        } else {
          _result = result;
        }
      });
    } catch (e) {
      // `importQuestionsLocally` 声称永不抛异常；真抛了说明是意料之外的
      // 情况（内存不足之类），同样不能吞掉。
      if (!mounted) return;
      setState(() {
        _error = '导入失败：$e';
        _uploading = false;
        _progress = null;
      });
    }
  }

  /// 把本地导入的 `error` 翻成「下一步怎么办」。
  ///
  /// 本地导入没有 HTTP 状态码，失败原因收敛成几类：解压 / 编码 / JSON 语法 /
  /// 空文件 / 库不可用 / 写入异常。文案沿用后端时代最有用的那几条（用户已经
  /// 熟悉「.tillroad 解压失败 → 重新导出」这种指引），不必重新学一套。
  ///
  /// 判断顺序有讲究：`JSON 顶层既不是数组…` 里也含「JSON」，所以先判具体
  /// 形状，再落到泛化的 JSON 分支。
  String _importErrorMessage(String raw) {
    if (raw.contains('解压失败')) {
      return '这个 .tillroad 文件解压失败，可能已损坏。'
          '请重新导出一次，或直接用 JSON 文件导入。';
    }
    if (raw.contains('既不是数组') || raw.contains('没有可导入的题目')) {
      return '没从文件里切出任何题目。请确认文件里有题目数组，'
          '且每道题都带题干（stem / question 字段）。';
    }
    if (raw.contains('UTF-8')) {
      return '文件不是合法的 UTF-8 文本，请另存为 UTF-8 后再试。';
    }
    if (raw.contains('本地数据库不可用')) {
      return _localUnavailableMessage;
    }
    if (raw.contains('写入本地失败')) {
      return '$raw\n本地库可能空间不足或文件损坏，'
          '请重启 App 后再试；反复失败请把这句话告诉开发者。';
    }
    if (raw.contains('JSON')) {
      return '$raw\n如果是题库提示词生成的 JSON，'
          '请确认它没有被聊天窗口截断（粘贴完整后再存文件）。';
    }
    return '导入失败：$raw';
  }

  @override
  Widget build(BuildContext context) {
    return CupertinoPageScaffold(
      backgroundColor: AppColors.groupedBackground,
      navigationBar: const CupertinoNavigationBar(
        middle: Text(
          '导入题目',
          style: TextStyle(
            fontFamily: kFontFamily,
            fontSize: 17,
            fontWeight: FontWeight.w600,
            color: AppColors.label,
          ),
        ),
      ),
      child: SafeArea(
        bottom: false,
        child: _result != null ? _buildResult(_result!) : _buildForm(),
      ),
    );
  }

  Widget _buildForm() {
    if (_loadingOptions) {
      return const Center(child: CupertinoActivityIndicator(radius: 12));
    }

    final PlatformFile? file = _file;
    final String? subjectId = _subjectId;

    return ListView(
      padding: const EdgeInsets.fromLTRB(16, 16, 16, 32),
      children: <Widget>[
        _CardBox(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: <Widget>[
              const SectionHeader(text: '1. 选择文件'),
              CupertinoButton(
                padding: EdgeInsets.zero,
                onPressed: _uploading ? null : _pickFile,
                child: Row(
                  children: <Widget>[
                    const Icon(
                      CupertinoIcons.folder,
                      size: 20,
                      color: AppColors.accent,
                    ),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Text(
                        file == null ? '选择文件' : file.name,
                        style: const TextStyle(
                          fontFamily: kFontFamily,
                          fontSize: 15,
                          color: AppColors.accent,
                        ),
                      ),
                    ),
                    if (file != null)
                      Text(
                        _sizeLabel(_fileBytes),
                        style: const TextStyle(
                          fontFamily: kFontFamily,
                          fontSize: 13,
                          color: AppColors.secondaryLabel,
                        ),
                      ),
                  ],
                ),
              ),
              const SizedBox(height: 6),
              Text(
                // ★ m36083 A3：入口只留两种格式，文案要写清各自用途，
                //   而不是干巴巴列两个扩展名（用户不知道 json 从哪来）。
                '支持 .json（题库生成提示词输出）和 .tillroad（App 导出文件），'
                '单个文件不超过 10MB。',
                style: const TextStyle(
                  fontFamily: kFontFamily,
                  fontSize: 12,
                  color: AppColors.secondaryLabel,
                ),
              ),
              // 大文件提醒（m23700「客户端进度 + 预检提示」的延续）。
              // 本地导入不联网，但解析要把整份 JSON 读进内存，所以「大文件」
              // 依旧是内存风险而不是带宽风险 —— 提示语跟着改，别再说上传。
              if (_fileBytes > kLargeImportBytes) ...<Widget>[
                const SizedBox(height: 8),
                _ImportNotice(
                  icon: CupertinoIcons.exclamationmark_triangle,
                  color: AppColors.dueSoon,
                  text:
                      '这个文件 ${_sizeLabel(_fileBytes)}，属于大文件。'
                      '解析与写入都在本机做，内存占用跟文件大小成正比，'
                      '建议先按题号拆成几份再导。',
                ),
              ],
              const SizedBox(height: 8),
              // m18680 C2 保留：系统选择器按 MIME 过滤时自定义扩展名可能变灰选不到，
              // 这里给一条不依赖 MIME 的通道：不过滤任何类型，选完自己按扩展名判。
              // ★ m36083 A2：「所有文件」不能去掉 —— 它是后端扩展名兜底在前端的
              //   唯一入口（Android 上 .json 常被报成 application/octet-stream）。
              CupertinoButton(
                padding: EdgeInsets.zero,
                onPressed: _uploading ? null : () => _pickFile(anyFile: true),
                child: const Text(
                  '选不到文件？用「所有文件」打开',
                  style: TextStyle(
                    fontFamily: kFontFamily,
                    fontSize: 13,
                    color: AppColors.accent,
                  ),
                ),
              ),
            ],
          ),
        ),
        const SizedBox(height: 12),
        _CardBox(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: <Widget>[
              const SectionHeader(text: '2. 选择科目'),
              // 科目归属两模式（与后端 subject_mode 同值）。默认「从文件读取」——
              // 文件里本来就写了科目，再让用户选一遍是重复劳动且容易选错。
              Row(
                children: <Widget>[
                  _Chip(
                    label: '从文件读取',
                    selected: _isFromFile,
                    onTap: () => _setSubjectMode(kSubjectModeFromFile),
                  ),
                  const SizedBox(width: 8),
                  _Chip(
                    label: '统一指定',
                    selected: !_isFromFile,
                    onTap: () => _setSubjectMode(kSubjectModeUniform),
                  ),
                ],
              ),
              const SizedBox(height: 8),
              Text(
                _isFromFile
                    ? '每道题按自己携带的科目名入库；下面选的科目只当兜底：'
                          '文件里没有科目名时，会归到这里选的兜底科目。'
                    : '所有题都归到下面选中的科目。',
                style: const TextStyle(
                  fontFamily: kFontFamily,
                  fontSize: 12,
                  height: 1.4,
                  color: AppColors.secondaryLabel,
                ),
              ),
              if (_isFromFile) ...<Widget>[
                const SizedBox(height: 8),
                const _ImportNotice(
                  icon: CupertinoIcons.arrow_branch,
                  color: AppColors.accent,
                  text: '不选科目也能直接导入。考点也由文件里的 node 自动匹配或创建，无需在这里选。',
                ),
              ],
              const SizedBox(height: 8),
              if (_profiles.isEmpty)
                const Text(
                  '还没有考试档案，请先在「我的 → 考试配置」中添加考试目标与科目。',
                  style: TextStyle(
                    fontFamily: kFontFamily,
                    fontSize: 13,
                    color: AppColors.secondaryLabel,
                  ),
                )
              else ...<Widget>[
                if (_isFromFile) ...<Widget>[
                  const Text(
                    '兜底科目（可选）',
                    style: TextStyle(
                      fontFamily: kFontFamily,
                      fontSize: 13,
                      color: AppColors.secondaryLabel,
                    ),
                  ),
                  const SizedBox(height: 8),
                ],
                for (final Map<String, Object?> profile in _profiles)
                  _ProfileSubjectPicker(
                    profile: profile,
                    subjectId: subjectId,
                    onPickSubject: _pickSubject,
                  ),
              ],
            ],
          ),
        ),
        const SizedBox(height: 12),
        if (!_isFromFile && _knowledgeNodes.isNotEmpty)
          _CardBox(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: <Widget>[
                const SectionHeader(text: '3. 选择考点（可选）'),
                _WrapChips(
                  options: <Map<String, Object?>>[
                    <String, Object?>{'id': '', 'title': '不指定考点'},
                    ..._knowledgeNodes,
                  ],
                  selectedId: _knowledgeNodeId ?? '',
                  onPick: (String id) {
                    setState(() {
                      _knowledgeNodeId = id.isEmpty ? null : id;
                    });
                  },
                ),
              ],
            ),
          ),
        // from_file 模式下考点由文件里的 node 决定，这里只做只读说明，
        // 不展示可选 chip（否则用户会以为选了就能生效）。
        if (_isFromFile) ...<Widget>[
          const SizedBox(height: 12),
          _CardBox(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: <Widget>[
                const SectionHeader(text: '3. 选择考点'),
                Text(
                  '考点由文件里每道题的 node 字段自动匹配；'
                  '文件里的考点在本地题库里不存在时，会自动逐层创建'
                  '（结果页会列出新建的考点路径）。',
                  style: const TextStyle(
                    fontFamily: kFontFamily,
                    fontSize: 13,
                    height: 1.4,
                    color: AppColors.secondaryLabel,
                  ),
                ),
              ],
            ),
          ),
        ],
        // 本地库不可用时在按钮上方就给出原因：用户点不到按钮的时候，
        // 最想知道的是「为什么」以及「现在能做什么」，别让他去翻设置页。
        if (!kLocalDbReady) ...<Widget>[
          const SizedBox(height: 12),
          _ImportNotice(
            icon: CupertinoIcons.exclamationmark_circle,
            color: AppColors.overdue,
            text: _localUnavailableMessage,
          ),
        ],
        if (_error != null) ...<Widget>[
          const SizedBox(height: 12),
          _ErrorBanner(message: _error!),
        ],
        const SizedBox(height: 20),
        CupertinoButton.filled(
          // from_file 模式下不要求选科目（只要有文件就能提交）；
          // uniform 模式仍需要科目。本地库不可用时直接禁用：点了也只会弹一句
          // 「本地题库不可用」，不如一开始就禁用并写清原因（见上面的提示卡）。
          onPressed:
              (_uploading ||
                  file == null ||
                  !kLocalDbReady ||
                  (!_isFromFile && subjectId == null))
              ? null
              : _openPreview,
          child: _uploading
              ? const CupertinoActivityIndicator(color: CupertinoColors.white)
              : const Text(
                  '开始导入',
                  style: TextStyle(
                    fontFamily: kFontFamily,
                    fontSize: 17,
                    color: CupertinoColors.white,
                  ),
                ),
        ),
        if (_uploading) ...<Widget>[
          const SizedBox(height: 12),
          _ImportProgress(progress: _progress),
        ],
      ],
    );
  }

  Widget _buildResult(ImportLocalResult result) {
    // 真正动过库才算「成功」（新增或覆盖）。
    final bool anySuccess = result.isSuccess;
    // 但「全部被跳过」不是失败：库里本来就有这些题，用户看得懂。
    // 两者必须分开说 —— 全都显示成绿的「导入完成」会让人以为换了新版本，
    // 全都显示成红的「失败」又会让人以为文件有问题。
    final bool allSkipped = result.allSkipped;
    final bool hasSubjectStats = result.subjectMatches.isNotEmpty;
    final bool hasUnmatched = result.unmatchedSubjects.isNotEmpty;
    final bool hasNodeCreated =
        result.nodesCreated > 0 || result.createdNodePaths.isNotEmpty;
    return ListView(
      padding: const EdgeInsets.fromLTRB(16, 24, 16, 32),
      children: <Widget>[
        Icon(
          anySuccess
              ? CupertinoIcons.checkmark_seal_fill
              : CupertinoIcons.info_circle,
          size: 44,
          color: anySuccess ? AppColors.normal : AppColors.dueSoon,
        ),
        const SizedBox(height: 12),
        Text(
          anySuccess ? '导入完成' : (allSkipped ? '没有新题入库（全部已存在）' : '没有新题入库'),
          textAlign: TextAlign.center,
          style: const TextStyle(
            fontFamily: kFontFamily,
            fontSize: 20,
            fontWeight: FontWeight.w600,
            color: AppColors.label,
          ),
        ),
        const SizedBox(height: 6),
        // 标题下第一行给出用户最关心的四件事：新增 / 覆盖 / 跳过 / 解析失败。
        // 旧版只写「新增 N / 重复 M」，覆盖成功数埋在下面的计数卡里、且
        // 「重复 0」极易被读成「覆盖 0」（用户实测误读），所以这里直接点名。
        Text(
          '新增 ${result.added} 道 / 覆盖 ${result.overwritten} 道 / '
          '跳过 ${result.duplicated} 道 / 解析失败 ${result.failed} 道',
          textAlign: TextAlign.center,
          style: const TextStyle(
            fontFamily: kFontFamily,
            fontSize: 14,
            color: AppColors.secondaryLabel,
          ),
        ),
        _CardBox(
          child: Column(
            children: <Widget>[
              _ResultRow(label: '新增题目', value: '${result.added}'),
              // 「已覆盖」即使为 0 也显示：保持行位稳定，用户不会因为
              // 某次结果页少一行而以为界面变了。
              _ResultRow(label: '已覆盖', value: '${result.overwritten}'),
              _ResultRow(label: '已存在（跳过）', value: '${result.duplicated}'),
              _ResultRow(label: '解析失败', value: '${result.failed}'),
              if (result.overwriteFailures.isNotEmpty)
                _ResultRow(
                  label: '覆盖失败',
                  value: '${result.overwriteFailures.length}',
                  valueColor: AppColors.dueSoon,
                ),
              // 全程本地的耗时是有用的信任信号：几百道题通常在一秒内，
              // 用户看到这个数就知道「不用等网络」，不会反复点重试。
              Padding(
                padding: const EdgeInsets.only(top: 6),
                child: Text(
                  '耗时 ${(result.elapsedMs / 1000).toStringAsFixed(2)} 秒'
                  '（全程在本机完成，未联网）',
                  style: const TextStyle(
                    fontFamily: kFontFamily,
                    fontSize: 12,
                    color: AppColors.tertiaryLabel,
                  ),
                ),
              ),
            ],
          ),
        ),
        // ── 科目归属：文件里的 subject 名落到了本地哪个科目 ────────────────
        // 与云端时代「科目匹配结果」的区别：那时是「文件里的名字 → 云端科目」，
        // 现在是「文件里的名字 → 本地科目」，匹配不到就归兜底的「未分类」。
        if (hasSubjectStats) ...<Widget>[
          const SizedBox(height: 16),
          const SectionHeader(text: '科目归属'),
          _CardBox(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: <Widget>[
                for (final ImportLocalSubjectCount s in result.subjectMatches)
                  _ResultRow(
                    label: importSubjectRowLabel(s),
                    value: '${s.count}',
                  ),
                if (hasUnmatched)
                  Padding(
                    padding: const EdgeInsets.only(top: 8),
                    child: _ImportNotice(
                      icon: CupertinoIcons.info_circle,
                      color: AppColors.dueSoon,
                      text:
                          '这些科目名在本地题库里没有同名科目：'
                          '${result.unmatchedSubjects.join('、')}。'
                          '对应的题已归入兜底的「$kImportFallbackSubjectName」，'
                          '可到题库管理页批量移动到正确科目。',
                    ),
                  ),
              ],
            ),
          ),
        ],
        // ── 自动创建的考点：文件里的 node 路径在本地不存在时逐层建出来 ────
        if (hasNodeCreated) ...<Widget>[
          const SizedBox(height: 16),
          const SectionHeader(text: '自动创建的考点'),
          _CardBox(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: <Widget>[
                _ResultRow(label: '新建考点', value: '${result.nodesCreated}'),
                for (final String path in result.createdNodePaths)
                  Padding(
                    padding: const EdgeInsets.only(top: 6),
                    child: Text(
                      '· $path',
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
          ),
        ],
        if (result.duplicates.isNotEmpty) ...<Widget>[
          const SizedBox(height: 16),
          SectionHeader(
            text: result.overwritten > 0 ? '重复的题（已覆盖）' : '已存在的题（未重复入库）',
          ),
          _CardBox(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: <Widget>[
                for (int i = 0; i < result.duplicates.length; i++)
                  Padding(
                    padding: EdgeInsets.only(
                      bottom: i == result.duplicates.length - 1 ? 0 : 8,
                    ),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: <Widget>[
                        Text(
                          '${i + 1}. ${result.duplicates[i].shortStem}',
                          style: const TextStyle(
                            fontFamily: kFontFamily,
                            fontSize: 13,
                            height: 1.4,
                            color: AppColors.secondaryLabel,
                          ),
                        ),
                        // 「文件内重复」和「题库已有」是两种完全不同的情况：
                        // 前者换一份文件就能导进去，后者本来就在库里。
                        Text(
                          result.duplicates[i].reason,
                          style: const TextStyle(
                            fontFamily: kFontFamily,
                            fontSize: 12,
                            color: AppColors.tertiaryLabel,
                          ),
                        ),
                      ],
                    ),
                  ),
                // 明细有上限（`kImportMaxDuplicateDetails`）。条数少于总数时
                // 如实说明，别让用户以为「就这几条」。
                if (result.duplicates.length < result.duplicated)
                  Padding(
                    padding: const EdgeInsets.only(top: 8),
                    child: Text(
                      '只列出了前 ${result.duplicates.length} 条明细，'
                      '共 ${result.duplicated} 道重复。',
                      style: const TextStyle(
                        fontFamily: kFontFamily,
                        fontSize: 12,
                        color: AppColors.tertiaryLabel,
                      ),
                    ),
                  ),
              ],
            ),
          ),
        ],
        if (result.errors.isNotEmpty) ...<Widget>[
          const SizedBox(height: 16),
          const SectionHeader(text: '解析失败的题'),
          _CardBox(
            child: Column(
              children: <Widget>[
                for (final String e in result.errors)
                  Padding(
                    padding: const EdgeInsets.only(bottom: 6),
                    child: Text(
                      e,
                      style: const TextStyle(
                        fontFamily: kFontFamily,
                        fontSize: 13,
                        color: AppColors.overdue,
                      ),
                    ),
                  ),
              ],
            ),
          ),
        ],
        // A7：附加表部分恢复失败只告警，不否定题目导入主结果。
        if (result.warnings.isNotEmpty) ...<Widget>[
          const SizedBox(height: 16),
          const SectionHeader(text: '部分历史数据未恢复'),
          _CardBox(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: <Widget>[
                for (final String w in result.warnings)
                  Padding(
                    padding: const EdgeInsets.only(bottom: 6),
                    child: Text(
                      w,
                      style: const TextStyle(
                        fontFamily: kFontFamily,
                        fontSize: 13,
                        color: AppColors.dueSoon,
                      ),
                    ),
                  ),
              ],
            ),
          ),
        ],
        const SizedBox(height: 24),
        CupertinoButton.filled(
          // 把「有没有题真的落库」回传给上一页，题库页据此决定要不要刷新
          // （全部重复时题库内容没变，不必白刷一次）。
          onPressed: () {
            Navigator.of(context).pop(anySuccess);
          },
          child: const Text(
            '完成',
            style: TextStyle(
              fontFamily: kFontFamily,
              fontSize: 17,
              color: CupertinoColors.white,
            ),
          ),
        ),
      ],
    );
  }

  static String _sizeLabel(int bytes) {
    if (bytes <= 0) return '—';
    if (bytes < 1024) return '$bytes B';
    if (bytes < 1024 * 1024) {
      return '${(bytes / 1024).toStringAsFixed(1)} KB';
    }
    return '${(bytes / (1024 * 1024)).toStringAsFixed(1)} MB';
  }
}

/// 一个考试档案下的科目列表（点击即选中该科目）。
class _ProfileSubjectPicker extends StatefulWidget {
  const _ProfileSubjectPicker({
    required this.profile,
    required this.subjectId,
    required this.onPickSubject,
  });

  final Map<String, Object?> profile;
  final String? subjectId;
  final Future<void> Function(String subjectId) onPickSubject;

  @override
  State<_ProfileSubjectPicker> createState() => _ProfileSubjectPickerState();
}

/// 导入页科目下拉的缓存 + 失效逻辑（F2：新建科目后立即生效）。
///
/// 抽成顶层函数是为了单测能直接验证「revision 变化 → 缓存作废 → 新科目可见」：
/// 页面原先用 State 私有 static 缓存，测试无法注入，Bug1 才会反复出现。
/// 缓存的键是档案 id，失效的尺子是 [kLocalDataRevision]——科目/考点新建、
/// 首填与刷新都会 bump 这个 notifier。
final Map<String, List<Map<String, Object?>>> _subjectPickerCache =
    <String, List<Map<String, Object?>>>{};
int _subjectPickerCacheRevision = -1;

Future<List<Map<String, Object?>>> loadImportSubjectOptions(
  String profileId,
) async {
  if (_subjectPickerCacheRevision != kLocalDataRevision.value) {
    _subjectPickerCache.clear();
    _subjectPickerCacheRevision = kLocalDataRevision.value;
  }
  if (profileId.isEmpty) return const <Map<String, Object?>>[];
  final List<Map<String, Object?>>? cached = _subjectPickerCache[profileId];
  if (cached != null) return cached;
  try {
    // 读本地 `subjects`（与导入写入的是同一份数据），不再打云端接口：
    // 云端科目 id 在本地表里不存在，选中它就等于给题目写一个孤儿外键。
    final List<Map<String, Object?>> list = await loadPracticeSubjects(
      profileId,
    );
    _subjectPickerCache[profileId] = list;
    return list;
  } catch (_) {
    // 本地库不可用 / 该档案下确实没科目 → 都渲染成「没有科目」。
    // 页面顶部的提示条已经说明本地库的问题，这里不重复报错。
    return const <Map<String, Object?>>[];
  }
}

class _ProfileSubjectPickerState extends State<_ProfileSubjectPicker> {
  late Future<List<Map<String, Object?>>> _future;

  @override
  void initState() {
    super.initState();
    _future = loadImportSubjectOptions('${widget.profile['id'] ?? ''}');
  }

  @override
  Widget build(BuildContext context) {
    final String label =
        '${widget.profile['target_label'] ?? widget.profile['label'] ?? '考试档案'}';
    return Padding(
      padding: const EdgeInsets.only(bottom: 8),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          Text(
            label,
            style: const TextStyle(
              fontFamily: kFontFamily,
              fontSize: 13,
              fontWeight: FontWeight.w600,
              color: AppColors.secondaryLabel,
            ),
          ),
          const SizedBox(height: 6),
          FutureBuilder<List<Map<String, Object?>>>(
            future: _future,
            builder:
                (
                  BuildContext context,
                  AsyncSnapshot<List<Map<String, Object?>>> snapshot,
                ) {
                  if (snapshot.connectionState == ConnectionState.waiting) {
                    return const Padding(
                      padding: EdgeInsets.all(6),
                      child: CupertinoActivityIndicator(radius: 8),
                    );
                  }
                  final List<Map<String, Object?>> subjects =
                      snapshot.data ?? const <Map<String, Object?>>[];
                  if (subjects.isEmpty) {
                    return const Padding(
                      padding: EdgeInsets.all(6),
                      child: Text(
                        '（该档案下没有科目）',
                        style: TextStyle(
                          fontFamily: kFontFamily,
                          fontSize: 12,
                          color: AppColors.tertiaryLabel,
                        ),
                      ),
                    );
                  }
                  return _WrapChips(
                    options: subjects,
                    selectedId: widget.subjectId ?? '',
                    onPick: (String id) {
                      widget.onPickSubject(id);
                    },
                  );
                },
          ),
        ],
      ),
    );
  }
}

/// 一组可点选的 chip（科目 / 考点）。
class _WrapChips extends StatelessWidget {
  const _WrapChips({
    required this.options,
    required this.selectedId,
    required this.onPick,
  });

  final List<Map<String, Object?>> options;
  final String selectedId;
  final void Function(String id) onPick;

  @override
  Widget build(BuildContext context) {
    return Wrap(
      spacing: 8,
      runSpacing: 8,
      children: <Widget>[
        for (final Map<String, Object?> option in options)
          _Chip(
            label: '${option['name'] ?? option['title'] ?? ''}',
            selected: '${option['id'] ?? ''}' == selectedId,
            onTap: () {
              onPick('${option['id'] ?? ''}');
            },
          ),
      ],
    );
  }
}

class _Chip extends StatelessWidget {
  const _Chip({
    required this.label,
    required this.selected,
    required this.onTap,
  });

  final String label;
  final bool selected;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    return GestureDetector(
      onTap: onTap,
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 7),
        decoration: BoxDecoration(
          color: selected ? AppColors.accent : AppColors.card,
          borderRadius: BorderRadius.circular(AppRadii.chip),
          border: Border.all(
            color: selected ? AppColors.accent : AppColors.separator,
            width: 0.5,
          ),
        ),
        child: Text(
          label,
          style: TextStyle(
            fontFamily: kFontFamily,
            fontSize: 13,
            color: selected ? CupertinoColors.white : AppColors.label,
          ),
        ),
      ),
    );
  }
}

/// 结果页里的一行数字。
class _ResultRow extends StatelessWidget {
  const _ResultRow({required this.label, required this.value, this.valueColor});
  final String label;
  final String value;
  final Color? valueColor;
  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 6),
      child: Row(
        mainAxisAlignment: MainAxisAlignment.spaceBetween,
        children: <Widget>[
          Text(
            label,
            style: const TextStyle(
              fontFamily: kFontFamily,
              fontSize: 15,
              color: AppColors.label,
            ),
          ),
          Text(
            value,
            style: TextStyle(
              fontFamily: kFontFamily,
              fontSize: 17,
              fontWeight: FontWeight.w600,
              color: valueColor ?? AppColors.accent,
            ),
          ),
        ],
      ),
    );
  }
}

/// 红色错误条。
class _ErrorBanner extends StatelessWidget {
  const _ErrorBanner({required this.message});

  final String message;

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        color: AppColors.overdue.withValues(alpha: 0.10),
        borderRadius: BorderRadius.circular(AppRadii.card),
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          const Icon(
            CupertinoIcons.exclamationmark_circle,
            size: 18,
            color: AppColors.overdue,
          ),
          const SizedBox(width: 8),
          Expanded(
            child: Text(
              message,
              style: const TextStyle(
                fontFamily: kFontFamily,
                fontSize: 13,
                height: 1.4,
                color: AppColors.overdue,
              ),
            ),
          ),
        ],
      ),
    );
  }
}

/// 白底圆角卡（与 profile_page / settings_page 同一套观感）。
class _CardBox extends StatelessWidget {
  const _CardBox({required this.child});

  final Widget child;

  @override
  Widget build(BuildContext context) {
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.all(16),
      decoration: BoxDecoration(
        color: AppColors.card,
        borderRadius: BorderRadius.circular(AppRadii.card),
        boxShadow: const <BoxShadow>[
          BoxShadow(
            color: Color(0x0F000000),
            blurRadius: 12,
            offset: Offset(0, 2),
          ),
        ],
      ),
      child: child,
    );
  }
}

/// 导入进度（四段：解析 → 查重 → 写入 → 完成）。
///
/// 文案与计数都由 `ImportLocalProgress.label` 提供（措辞与阶段定义放在
/// `local_import.dart` 里，跟着阶段一起演进），页面只负责画。
/// `progress == null` 表示「已开始但还没收到第一帧」（读文件字节的那一小段），
/// 这时给一条不确定进度的提示，别让用户对着静止的界面猜。
class _ImportProgress extends StatelessWidget {
  const _ImportProgress({this.progress});

  final ImportLocalProgress? progress;

  @override
  Widget build(BuildContext context) {
    final ImportLocalProgress? p = progress;
    final double? fraction = p?.fraction;
    final String title = p?.label ?? '正在读取文件…';
    // 每段配一句「这一段在干什么」，用户等待时知道在等什么、以及数据没出门。
    final String hint = switch (p?.phase) {
      ImportLocalPhase.parsing => '解压、解码、切题都在本机完成，文件不会上传。',
      ImportLocalPhase.deduping => '逐题算内容指纹，再与本地题库比对：内容完全相同才算重复。',
      ImportLocalPhase.writing => '科目、考点、题目在同一个事务里写本地数据库；中途失败会整批回滚。',
      ImportLocalPhase.done => '已写入本地数据库。',
      null => '文件读进内存后交给本地解析器，这一步通常很快。',
    };
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(
        color: AppColors.accent.withValues(alpha: 0.08),
        borderRadius: BorderRadius.circular(AppRadii.card),
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          const CupertinoActivityIndicator(radius: 9),
          const SizedBox(width: 12),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: <Widget>[
                Text(
                  title,
                  style: const TextStyle(
                    fontFamily: kFontFamily,
                    fontSize: 14,
                    fontWeight: FontWeight.w600,
                    color: AppColors.label,
                  ),
                ),
                // 只有拿得到确定比例时才画条（`fraction == null` 就是不知道总数）。
                if (fraction != null) ...<Widget>[
                  const SizedBox(height: 8),
                  ClipRRect(
                    borderRadius: BorderRadius.circular(2),
                    child: SizedBox(
                      height: 4,
                      child: Stack(
                        children: <Widget>[
                          const Positioned.fill(
                            child: ColoredBox(color: AppColors.separator),
                          ),
                          Positioned.fill(
                            child: FractionallySizedBox(
                              alignment: Alignment.centerLeft,
                              widthFactor: fraction,
                              child: const ColoredBox(color: AppColors.accent),
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
                ],
                const SizedBox(height: 4),
                Text(
                  hint,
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
    );
  }
}

/// 预检提示（颜色可调）。
class _ImportNotice extends StatelessWidget {
  const _ImportNotice({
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
      width: double.infinity,
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        color: color.withValues(alpha: 0.10),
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
                height: 1.4,
                color: AppColors.label,
              ),
            ),
          ),
        ],
      ),
    );
  }
}
