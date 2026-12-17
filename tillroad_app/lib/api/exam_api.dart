// 考试配置共享常量（题型标签 / 选项 / 文案 / 长度约束）。
//
// ── 顺带收敛两处重复定义 ──────────────────────────────────────────────────
// 「考试类型中文表」此前在 `exam_config_page.dart` 与
// `exam_profile_create_page.dart` 各写了一份（`Map` 一份、`List` 一份）。
// 两份表迟早漂移（比如加 'custom' 时只改一处），故在这里只留**一份真源**：
// `kExamTypeLabels`（值 → 标签）与 `kExamTypeOptions`（选项列表）。
//
// `exam_type` 含 'custom'（迁移 0006），对应可空列 `exam_type_custom`（≤20 字）。

/// `exam_type` 枚举 → 中文标签。
///
/// 含 `'custom'`（自定义）。只用于展示兜底，不做输入校验 ——
/// 枚举合法性由后端 `core/validators.mjs` 的 `validateExamType` 判定。
const Map<String, String> kExamTypeLabels = <String, String>{
  'civil_service': '公务员',
  'postgrad': '考研',
  'final_exam': '期末',
  'vocational': '职业资格',
  'adult_self_study': '成人自考',
  'custom': '自定义',
};

/// 新建页的「考试类型」选项（顺序即 UI 顺序）。
///
/// 与 [kExamTypeLabels] 严格一致：同一份枚举既做展示兜底又做选项列表，
/// 多一份定义就会漂移。
const List<({String value, String label})> kExamTypeOptions =
    <({String value, String label})>[
      (value: 'civil_service', label: '公务员'),
      (value: 'postgrad', label: '考研'),
      (value: 'final_exam', label: '期末'),
      (value: 'vocational', label: '职业资格'),
      (value: 'adult_self_study', label: '成人自考'),
      (value: 'custom', label: '自定义'),
    ];

/// 「每日可用分钟」的说明文案。抽成常量，避免散落在 UI 代码里。
const String kDailyMinutesHelp =
    '每日可用分钟：指每天可用于该考试学习的最大时长，达到上限后当日不再计入学习进度。';

/// 自定义考试类型名称的最大字数（后端 `exam_type_custom` 列约束 ≤20 字）。
const int kExamTypeCustomMaxLength = 20;
