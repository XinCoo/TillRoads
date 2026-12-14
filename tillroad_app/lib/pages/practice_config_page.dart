// 练习配置页（练习 R1 · 任务 C1）。
//
// 职责：选范围 → 抽题 → 把题交给答题页。
//   · 科目：来自 exam_profiles → subjects（与建单页同一套数据源）。
//   · 考点：可选，来自 subjects/:id/knowledge-nodes。
//   · 来源：我导入的 / 公共题 / 全部。
//   · 题量：10 / 20 / 30 / 50。
//
// ── 一条关键设计：题量不足不报错 ──────────────────────────────────────────
// 后端 `GET /questions/practice` 在该范围题量不足时返回 **200**，
// items 短于请求数，并额外给 `available` 字段（这是 R1 任务书的明确要求，
// 与模考的 `INSUFFICIENT_QUESTIONS` 400 行为不同）。
// 所以这一页不能把「不足」当错误处理，要先问用户「按 N 道开始？」。
//
// ── 数据源：本地优先（任务 D1）────────────────────────────────────────────
// 科目、考点、题目都先读本机 SQLite，读不到再回落云端：
//   · 冷启动不用等网络（首包 10–30s），离线也能抽题；
//   · 但「本地为空」不等于「没有数据」——首次填充可能还没跑完，所以本地
//     读空或读挂都回落云端；
//   · 页面**不把云端结果写回本地**：落库是 first_fill / refreshLocalFromCloud
//     的职责，页面顺手写会让 R3 对账时分不清一条数据是哪来的。
//   · 抽题走 `pickPracticeQuestions` —— 它额外给出每道题的云端身份
//     （serverId），「这一轮能不能上传云端会话」只靠这个判据，见 `_pickQuestions`。
import 'package:flutter/cupertino.dart';

import '../api/api_client.dart';
import '../api/defect_api.dart';
import '../api/practice_api.dart';
import '../config/api_config.dart';
import '../logging/app_logger.dart';
import '../local/local.dart'
    show
        LocalPracticePick,
        LocalPracticeQuestion,
        LocalQuestionSource,
        kLocalDbReady,
        kLocalFirstEnabled,
        loadExamProfiles,
        loadKnowledgeNodes,
        loadPracticeSubjects,
        pickPracticeQuestions;
import '../theme/app_theme.dart';
import '../widgets/form_field.dart';
import 'practice_answering_page.dart';

/// 可选题量（任务书 C1：10/20/30/50）。
const List<int> kPracticeCounts = <int>[10, 20, 30, 50];

class PracticeConfigPage extends StatefulWidget {
  const PracticeConfigPage({
    super.key,
    this.initialSubjectId,
    this.initialKnowledgeNodeId,
    this.initialSource = PracticeSource.all,
    this.initialExamProfileId,
    this.initialSubjectName,
  });

  /// 题库页「练习这批题」带进来的科目。
  final String? initialSubjectId;
  final String? initialKnowledgeNodeId;
  final PracticeSource initialSource;

  /// 题库页带进来的考试目标与科目名（「去归因」建单页要用）。
  final String? initialExamProfileId;
  final String? initialSubjectName;

  @override
  State<PracticeConfigPage> createState() => _PracticeConfigPageState();
}

class _PracticeConfigPageState extends State<PracticeConfigPage> {
  final DefectApi _defectApi = DefectApi();
  final PracticeApi _practiceApi = PracticeApi();

  List<Map<String, Object?>> _subjects = const <Map<String, Object?>>[];
  List<Map<String, Object?>> _nodes = const <Map<String, Object?>>[];

  String? _profileId;
  String? _subjectId;
  String? _nodeId;
  PracticeSource _source = PracticeSource.all;
  int _count = 10;

  bool _loadingProfiles = true;
  bool _loadingSubjects = false;
  bool _loadingNodes = false;
  bool _busy = false;
  String? _bannerError;

  @override
  void initState() {
    super.initState();
    _source = widget.initialSource;
    _subjectId = widget.initialSubjectId;
    _nodeId = widget.initialKnowledgeNodeId;
    _profileId = widget.initialExamProfileId;
    _loadProfiles();
  }

  @override
  void dispose() {
    _defectApi.close();
    _practiceApi.close();
    super.dispose();
  }

  /// 本地优先取一份「页面直接能渲染」的列表，读不到再回落云端。
  ///
  /// 为什么不干脆只读本地：本地空有两种完全不同的含义 ——「确实没建过」和
  /// 「首次填充还没跑完」。后者若当成空，新装用户会看到「暂无科目／暂无考点」，
  /// 而数据其实正在下载。
  ///
  /// 为什么本地抛异常也回落：磁盘满、库文件损坏这类问题不该把用户挡在
  /// 练习入口之外，云端那条路仍然可用（此时只是慢，不是不能练）。
  Future<List<Map<String, Object?>>> _localOrCloud({
    required String what,
    required Future<List<Map<String, Object?>>> Function() local,
    required Future<List<Map<String, Object?>>> Function() cloud,
  }) async {
    if (kLocalFirstEnabled && kLocalDbReady) {
      try {
        final List<Map<String, Object?>> rows = await local();
        if (rows.isNotEmpty) return rows;
        debugPrint('[practice-config] 本地$what为空，回落到云端');
      } catch (e) {
        debugPrint('[practice-config] 本地$what读取失败：$e');
      }
    }
    return cloud();
  }

  /// 抽题：本地优先，云端兜底。
  ///
  /// 返回统一成 [LocalPracticePick] 而不是两种类型：整轮要判断「有没有云端
  /// 没有的题」，而这个信息只在本地身份里存在。云端抽出来的题天然都带 uuid，
  /// 所以这里把 `localId` 与 `serverId` 都填成题目 id —— 下游不用分叉判断，
  /// 「可上传」自然是 true。
  Future<LocalPracticePick> _pickQuestions() async {
    if (kLocalFirstEnabled && kLocalDbReady) {
      try {
        final LocalPracticePick pick = await pickPracticeQuestions(
          userId: kDemoUserId,
          subjectId: _subjectId,
          knowledgeNodeId: _nodeId,
          count: _count,
          source: _localSource(_source),
        );
        AppLogger.instance.info(
          'LOCAL',
          '读取练习题 ${pick.items.length} 条（范围：$_subjectId / $_nodeId）',
        );
        // 本地一道都没有时才回落云端：只要本地有题就以本地为准。
        // 否则「本地 3 道 + 云端 40 道」的混合口径会让「题量不足」的
        // 提示在两次点击之间来回跳，用户根本判断不出到底有多少题。
        if (!pick.isEmpty) return pick;
        debugPrint('[practice-config] 本地这个范围没有题，回落到云端抽题');
      } catch (e) {
        debugPrint('[practice-config] 本地抽题失败：$e');
      }
    }

    final PracticePick cloudPick = await _practiceApi.pickQuestions(
      subjectId: _subjectId,
      knowledgeNodeId: _nodeId,
      source: _source,
      count: _count,
    );
    return LocalPracticePick(
      items: cloudPick.items
          .map(
            (PracticeQuestion q) =>
                LocalPracticeQuestion(question: q, localId: q.id, serverId: q.id),
          )
          .toList(growable: false),
      requested: cloudPick.requested,
      available: cloudPick.available,
    );
  }

  /// `PracticeSource` → `LocalQuestionSource`。
  ///
  /// 两个枚举成员同名同义（mine / public / all），但一个属于 api 层、
  /// 一个属于存储层，不能直接互转。写成穷尽的 switch：将来任一侧加成员
  /// 都会在这里编译报错，而不是悄悄落到默认值抽错范围。
  LocalQuestionSource _localSource(PracticeSource source) {
    return switch (source) {
      PracticeSource.mine => LocalQuestionSource.mine,
      PracticeSource.public => LocalQuestionSource.public,
      PracticeSource.all => LocalQuestionSource.all,
    };
  }

  Future<void> _loadProfiles() async {
    try {
      final List<Map<String, Object?>> profiles = await _localOrCloud(
        what: '考试目标',
        local: () => loadExamProfiles(kDemoUserId),
        cloud: () => _defectApi.fetchExamProfiles(kDemoUserId),
      );
      if (!mounted) return;
      setState(() {
        _profileId = _profileId ??
            (profiles.isEmpty ? null : '${profiles.first['id']}');
        _loadingProfiles = false;
      });
      if (_profileId != null) await _loadSubjects(_profileId!);
    } on ApiException catch (e) {
      if (!mounted) return;
      setState(() {
        _loadingProfiles = false;
        _bannerError = '考试目标加载失败：${e.message}';
      });
    }
  }

  Future<void> _loadSubjects(String profileId) async {
    setState(() => _loadingSubjects = true);
    try {
      final List<Map<String, Object?>> subjects = await _localOrCloud(
        what: '科目',
        local: () => loadPracticeSubjects(profileId),
        cloud: () => _defectApi.fetchSubjects(profileId),
      );
      if (!mounted) return;
      setState(() {
        _subjects = subjects;
        _loadingSubjects = false;
        // 预置的科目若不存在（题库页带来的），清掉避免对不上。
        if (_subjectId != null &&
            !subjects.any((Map<String, Object?> s) => '${s['id']}' == _subjectId)) {
          _subjectId = null;
          _nodeId = null;
        }
        if (_subjectId == null && subjects.isNotEmpty) {
          _subjectId = '${subjects.first['id']}';
        }
      });
      if (_subjectId != null) await _loadNodes(_subjectId!);
    } on ApiException catch (e) {
      if (!mounted) return;
      setState(() {
        _loadingSubjects = false;
        _bannerError = '科目加载失败：${e.message}';
      });
    }
  }

  Future<void> _loadNodes(String subjectId) async {
    setState(() => _loadingNodes = true);
    try {
      final List<Map<String, Object?>> nodes = await _localOrCloud(
        what: '考点',
        local: () => loadKnowledgeNodes(subjectId),
        cloud: () => _defectApi.fetchKnowledgeNodes(subjectId),
      );
      if (!mounted) return;
      setState(() {
        _nodes = nodes;
        _loadingNodes = false;
      });
    } on ApiException catch (e) {
      if (!mounted) return;
      setState(() {
        _loadingNodes = false;
        _bannerError = '考点加载失败：${e.message}';
      });
    }
  }

  void _pickSubject(String? subjectId) {
    setState(() {
      _subjectId = subjectId;
      _nodeId = null;
      _nodes = const <Map<String, Object?>>[];
    });
    if (subjectId != null) _loadNodes(subjectId);
  }

  String _subjectName(String? id) {
    if (id == null) return '';
    for (final Map<String, Object?> s in _subjects) {
      if ('${s['id']}' == id) return '${s['name'] ?? ''}';
    }
    return widget.initialSubjectName ?? '';
  }

  /// 抽题并进入答题页。
  Future<void> _start() async {
    if (_busy) return;
    setState(() {
      _busy = true;
      _bannerError = null;
    });
    try {
      final LocalPracticePick pick = await _pickQuestions();
      if (!mounted) return;

      if (pick.items.isEmpty) {
        setState(() {
          _busy = false;
          _bannerError = '这个范围里还没有题目。先导入或建几道题再来练习。';
        });
        return;
      }

      // 题量不足 → 先问用户，不擅自缩水。
      if (pick.insufficient) {
        final bool? go = await _confirmFewQuestions(pick.items.length);
        if (!mounted) return;
        if (go != true) {
          setState(() => _busy = false);
          return;
        }
      }

      setState(() => _busy = false);
      await Navigator.of(context).push<void>(
        appRoute<void>(
          context,
          PracticeAnsweringPage(
            questions: pick.questions,
            // 把「只在本机」的题 id 一并交给答题页：整轮是否上传只要一个布尔，
            // 但结果页要按题判断能不能标掌握度 / 建缺陷单（这两个写操作都
            // 必须拿云端 uuid）。传 id 集合而不是数量：本页渲染用的
            // `PracticeQuestion.id` 与结果页的 `questionId` 是同一个值，能直接对上。
            localOnlyQuestionIds: pick.items
                .where((LocalPracticeQuestion q) => q.isLocalOnly)
                .map((LocalPracticeQuestion q) => q.question.id)
                .toSet(),
            source: _source,
            subjectId: _subjectId,
            knowledgeNodeId: _nodeId,
            examProfileId: _profileId,
            subjectName: _subjectName(_subjectId),
          ),
        ),
      );
    } on ApiException catch (e) {
      if (!mounted) return;
      setState(() {
        _busy = false;
        _bannerError = e.isNetworkError
            ? '${e.message}\n请确认后端在运行，然后重试。'
            : e.message;
      });
    }
  }

  Future<bool?> _confirmFewQuestions(int available) {
    return showCupertinoDialog<bool>(
      context: context,
      builder: (BuildContext ctx) => CupertinoAlertDialog(
        title: const Text(
          '题目不够',
          style: TextStyle(fontFamily: kFontFamily, fontSize: 17),
        ),
        content: Text(
          '该范围只有 $available 道题，是否按 $available 道开始？',
          style: const TextStyle(fontFamily: kFontFamily, fontSize: 14),
        ),
        actions: <Widget>[
          CupertinoDialogAction(
            onPressed: () => Navigator.of(ctx).pop(false),
            child: const Text(
              '取消',
              style: TextStyle(fontFamily: kFontFamily),
            ),
          ),
          CupertinoDialogAction(
            isDefaultAction: true,
            onPressed: () => Navigator.of(ctx).pop(true),
            child: const Text(
              '开始练习',
              style: TextStyle(fontFamily: kFontFamily),
            ),
          ),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    return FormScaffold(
      title: '开始练习',
      children: <Widget>[
        if (_bannerError != null)
          FormErrorBanner(message: _bannerError!),
        FormFieldGroup(
          label: '来源',
          required: true,
          hint: '「我导入的」的题有标准答案，可自动判分；「公共题」没有答案，需要你自己评对错',
          child: FormChipGroup(
            options: PracticeSource.values
                .map((PracticeSource s) => s.wire)
                .toList(growable: false),
            selected: _source.wire,
            labelOf: (String wire) =>
                PracticeSource.fromWire(wire).label,
            onChanged: (String wire) =>
                setState(() => _source = PracticeSource.fromWire(wire)),
          ),
        ),
        FormFieldGroup(
          label: '题量',
          required: true,
          hint: '实际能抽到多少题由题库决定；不够时会先问你',
          child: FormChipGroup(
            options: kPracticeCounts.map((int c) => '$c').toList(growable: false),
            selected: '$_count',
            labelOf: (String c) => '$c 道',
            onChanged: (String c) => setState(() => _count = int.parse(c)),
          ),
        ),
        FormFieldGroup(
          label: '科目',
          hint: _loadingProfiles
              ? '正在加载考试目标…'
              : (_loadingSubjects
                  ? '正在加载科目…'
                  : '不选则从全部科目里抽题'),
          child: _loadingProfiles || _loadingSubjects
              ? const Padding(
                  padding: EdgeInsets.symmetric(vertical: 8),
                  child: SizedBox(
                    width: 20,
                    height: 20,
                    child: CupertinoActivityIndicator(radius: 9),
                  ),
                )
              : (_subjects.isEmpty
                  ? const FormEmptyHint(text: '暂无科目，请先在「考试配置」里建一个')
                  : FormChipGroup(
                      options: _subjects
                          .map((Map<String, Object?> s) => '${s['id']}')
                          .toList(growable: false),
                      selected: _subjectId,
                      labelOf: (String id) {
                        for (final Map<String, Object?> s in _subjects) {
                          if ('${s['id']}' == id) return '${s['name'] ?? ''}';
                        }
                        return id;
                      },
                      onChanged: _pickSubject,
                    )),
        ),
        FormFieldGroup(
          label: '考点',
          hint: _loadingNodes
              ? '正在加载考点…'
              : (_nodes.isEmpty ? '该科目下暂无考点，可不选' : '可不选；选了只抽该考点的题'),
          child: _loadingNodes
              ? const Padding(
                  padding: EdgeInsets.symmetric(vertical: 8),
                  child: SizedBox(
                    width: 20,
                    height: 20,
                    child: CupertinoActivityIndicator(radius: 9),
                  ),
                )
              : (_nodes.isEmpty
                  ? const FormEmptyHint(text: '暂无可选考点')
                  : FormChipGroup(
                      options: _nodes
                          .map((Map<String, Object?> n) => '${n['id']}')
                          .toList(growable: false),
                      selected: _nodeId,
                      labelOf: (String id) {
                        final int idx = _nodes.indexWhere(
                          (Map<String, Object?> n) => '${n['id']}' == id,
                        );
                        if (idx < 0) return id;
                        final String freq = '${_nodes[idx]['freq_tag'] ?? ''}';
                        final String suffix = switch (freq) {
                          'high' => ' · 高频',
                          'mid' => ' · 中频',
                          'low' => ' · 低频',
                          _ => '',
                        };
                        return '${_nodes[idx]['title'] ?? ''}$suffix';
                      },
                      onChanged: (String v) => setState(() {
                        _nodeId = _nodeId == v ? null : v;
                      }),
                    )),
        ),
        const SizedBox(height: 8),
        FormSubmitButton(
          label: '抽题并开始',
          busy: _busy,
          onPressed: _start,
        ),
        const SizedBox(height: 12),
        Text(
          '练习不限时。抽到的题都同步过云端时，提交会存一次云端练习记录，'
          '可以在「我的 → 练习记录」里回看；含「只在本机」的题时整轮不上传，'
          '成绩只按本地判分显示。',
          style: const TextStyle(
            fontFamily: kFontFamily,
            fontSize: 12,
            height: 1.4,
            color: AppColors.tertiaryLabel,
          ),
        ),
      ],
    );
  }
}
