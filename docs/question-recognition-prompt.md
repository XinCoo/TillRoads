# 题目识别提示词（TillRoads 本地导入口径）

本提示词用于把题目原文/批量题目文件切成**符合本地 App 落库与判分口径**的结构化 JSON。所有字段、枚举、默认值、上限均以 `tillroad_app/lib/local/` 下的真实实现为准；文末「附录：字段与代码逐项核对表」给出逐项源码位置。

> 口径提示：本 App 的题目导入是**纯本地**流程（解析文件 → 去重 → 单事务写本地 SQLite）。旧版本文档中的云端导入端点 `POST /questions/import`、`POST /questions` 已废弃，见第十节。

---

## 一、输出硬约束（必须严格遵守）

1. **只输出纯 JSON 对象**，不要 Markdown 代码围栏（不要 ```json ... ```），不要解释、前后缀、注释。
2. **键名不得带空格**，统一使用本文列出的 snake_case 键名（如 `answer_spec`、`answer_mode`、`needs_review`）。代码会用 `_snakeizeJsonKey` 把 camelCase/空格/连字符归一为 snake_case，但不要依赖该兜底。
3. **UTF-8 编码，无 BOM**（U+FEFF）。导入器会主动剥离 BOM，但源文本仍须规范。
4. **不得有尾随逗号**（trailing comma），字符串使用标准 JSON 转义。
5. 顶层必须是一个对象；批量题目使用顶层 `questions` 数组（导入器也接受 `items` / `data` / `list`，以及 `data.data`）。

---

## 二、判分字段完整规格

### 2.1 顶层字段

| 字段 | 类型 | 必填 | 说明 |
| --- | --- | --- | --- |
| `type` | string | 是 | 题型，必须在白名单内（见第十一节） |
| `stem` | string | 是 | 题干；填空题的空格写作 `（  ）` |
| `subject` | string | 否 | 科目名；缺失/未匹配走「未分类」兜底。代码读 `subject`（或 `source_subject_id`），**不读 `subject_name`** |
| `node` | string（按 `/` 拆）或 object `{title,path}`；**不支持裸数组 List** | 否 | 考点路径：string 按 `/` 拆层，或 `{"title":...,"path":[...]}`；最多 3 层。裸数组会被当成字符串拆出错误标题。**不读 `knowledge_node_path`** |
| `options` | array&lt;string&gt; | 否 | 选项，如 `["A. ...","B. ..."]`；单选/多选必填 |
| `answer` | string | 否 | 标准答案；**多空用 ` \| ` 分隔**；空答案写 `""` |
| `analysis` | string | 否 | 解析 |
| `difficulty` | string | 否 | `easy` / `medium` / `hard`（中文「简单/中等/困难」由代码归一） |
| `tags` | array&lt;string&gt; | 否 | 标签，建议 0–4 个（代码硬上限 10） |
| `needs_review` | bool 或 `"true"` | 否 | 切题不确定标记；空答案题必须为 true |
| `review_note` | string | 否 | 需人工复核的原因说明 |
| `answer_spec` | object | 否 | 判分规格，结构见 2.2；AI 生成时 `review_status` 一律 `pending` |

### 2.2 `answer_spec` 结构

```
answer_spec := {
  "answer_mode": "objective" | "subjective",   // 默认 "subjective"
  "blanks": [                                  // 默认 []
    {
      "canonical": string,                      // 本空标准答案（必填）
      "accept": [string, ...],                  // 常见同义/简称/可接受写法
      "tokens": [string, ...],                  // 命中要点关键词（完整词，≥2字）
      "unordered_items": bool                   // 单空内并列列举是否无序，默认 false
    }
  ],
  "blanks_unordered": bool,                     // 多空之间是否可互换，默认 false
  "rubric": {                                   // 客观简答题的要点集；可为 null/缺省
    "points": [
      {
        "key": string,                          // 要点名（必填）
        "tokens": [string, ...],                // 该要点命中词
        "required": bool                        // 是否必备要点，默认 false
      }
    ],
    "pass_ratio": number                        // 命中率阈值，默认 0.8
  } | null,
  "review_status": "pending" | "approved" | "rejected"  // 默认 "pending"
}
```

字段语义：

- `blanks[i].canonical`：本空标准答案。代码读取时兼容 `canonical` → `answer` → `''` 的回退，但输出必须写 `canonical`。
- `blanks[i].accept`：同义/简称候选，命中任意一个即算该空命中。
- `blanks[i].tokens`：该空必须包含的关键词集合；全部包含才算命中。注意 `tokens` 为空数组时**不会**参与关键词判定。
- `blanks[i].unordered_items`：为 true 时，空内列举按「集合相等」比对（忽略顺序）；为 false 时按列表包含关系比对。
- `blanks_unordered`：为 true 时，**多空之间**按多重集匹配（任意空答案可放到任意位置）；为 false（默认）时按位置逐空比对。
- `rubric.points[].required`：为 true 的要点**必须全部命中**，否则整题判错；其余要点按命中率统计。
- `rubric.pass_ratio`：命中率阈值，`0 < r <= 1` 时取该值，越界或非法值回退默认 **0.8**。
- `answer_mode`：`objective`（有唯一确定要点集合，走 spec 判分）或 `subjective`（开放论述，走自评）。
- `review_status`：`pending`（待审）、`approved`（已通过）、`rejected`（已驳回）。代码只把 `approved` 视为通过，其余取值一律按未通过处理。

### 2.3 完整 JSON 示例

```json
{
  "type": "short_answer",
  "stem": "简述新民主主义革命的三大法宝。",
  "subject": "政治",
  "node": "毛泽东思想/新民主主义革命理论",
  "answer": "统一战线、武装斗争、党的建设",
  "analysis": "三大法宝是相互联系的有机整体。",
  "difficulty": "medium",
  "tags": ["三大法宝", "新民主主义革命"],
  "needs_review": false,
  "answer_spec": {
    "answer_mode": "objective",
    "blanks": [],
    "blanks_unordered": false,
    "rubric": {
      "points": [
        {"key": "统一战线", "tokens": ["统一战线"], "required": true},
        {"key": "武装斗争", "tokens": ["武装斗争"], "required": true},
        {"key": "党的建设", "tokens": ["党的建设"], "required": true}
      ],
      "pass_ratio": 0.8
    },
    "review_status": "pending"
  }
}
```

> 上方代码块仅为本文档的示例展示；**实际给 AI 的输出不得带代码围栏**（见第一节）。

---

## 三、四个易混字段的语义边界（严禁混淆）

| 字段 | 所属层 | 含义 | 取值 | 与其他字段的关系 |
| --- | --- | --- | --- | --- |
| `is_subjective` | **题型层**（由 `type` 推导，不由 AI 直接写） | 该题是否使用自由文本作答 | true / false | 白名单中 `fill`、`calculation`、`short_answer`、`subjective`、`essay` 为 true；**`short_answer` 仍为 true**。choice / multi / judge 为 false |
| `answer_mode` | **判分模式层**（写在 `answer_spec` 内） | 该题按客观要点判分还是开放自评 | `objective` / `subjective` | 默认 `subjective`。只有 `objective` + spec 已 approved + rubric 有效才启用自动判分 |
| `needs_review` | **切题不确定标记**（题目层） | AI 对题型/答案的判定不确定，需人工复核 | true / false | 空答案题必须为 true；题型靠猜（如凭选项数量推断单选/多选且答案无法确认）时也置 true |
| `review_status` | **spec/rubric 审核状态**（写在 `answer_spec` 内） | 判分规格是否经过人工审核 | `pending` / `approved` / `rejected` | AI 生成一律 `pending`；未 approved 时 App 回退自评，与 `needs_review` 无关 |

**关键区分：**

1. `is_subjective` 说的是「这题怎么作答」，`answer_mode` 说的是「这题怎么判分」。一道题可以同时 `is_subjective=true` 且 `answer_mode=objective`（例如客观简答题：自由文本作答，但按要点集自动判分）。
2. `needs_review` 标记的是**题目识别本身**是否可靠；`review_status` 标记的是**判分规格**是否审核通过。两者独立。
3. `review_status="rejected"` 与 `"pending"` 在判分行为上等价（都不启用自动判分），但语义不同：rejected 表示人工已看过并否决。

---

## 四、审核状态与回退自评（必须落实）

1. **AI 生成的任何 `answer_spec` / `rubric`，`review_status` 一律写 `"pending"`**。不得写 `"approved"`，不得省略该字段（省略后代码默认值也是 `pending`，但要显式写出）。
2. **未 approved 时 App 回退自评**：
   - 填空题：只要 spec 存在且未 approved，直接走「自评」结果（`isCorrect = null`，前端提示人工判断），**不启用自动判分**。
   - 简答题：spec 为空、未 approved、`answer_mode != objective`、rubric 为空或 points 为空，任一满足即回退自评。
   - 其他题型：spec 存在且未 approved 时同样回退自评。
3. 回退自评的结果不写入 mastery 的自动判分逻辑；`gradedBy` 记为 `manual`/自评，`meta` 中仍可带 `specFingerprint` 供人工复核时定位 spec 版本。
4. `AnswerSpec.fingerprint` 是 `jsonEncode(toJson())` 的 FNV-1a 哈希；spec 内容变化会导致指纹变化，便于追踪「人工审核时看到的是哪一版」。
5. 人工在 App 内审核通过（approved）后，同一 spec 才会启用自动判分；改动 spec 应重置为 pending 重新审核。

---

## 五、多空规则

1. **答案分隔**：`answer` 中多个空的标准答案用 ` \| `（竖线，前后可带空格）分隔，例如 `统一战线 | 武装斗争 | 党的建设`。代码实际按 `|` 切分并 trim，因此空格不是硬性要求，但输出统一用 ` \| ` 便于阅读。
2. **空数一致性**：`answer` 用 `|` 切出的段数必须与题干中 `（  ）` 空位数一致。不一致时 App **退化为单输入框 + 人工判定**（不会硬按错位判分）；此时应同时把 `needs_review` 置 true 并在 `review_note` 说明。
3. **默认按位置比对**：`blanks_unordered=false`（默认）时，`blanks[0]` 对应第 1 个空，`blanks[1]` 对应第 2 个空，依此类推。整题只有**所有空都命中**才算正确。
4. **多空语义可互换才设 `blanks_unordered=true`**：仅当各空的答案在语义上完全可以交换时才设为 true；生成规范中最典型的是**两空语义可互换**（例如「XX 的发现者是（  ），YY 的发现者是（  ）」，答案只是两个并列人名、互换后题意不变）。三空及以上默认按位置，除非全部空均可互换。代码按多重集匹配，避免「答案填对但顺序不同」被误判。
5. **单空内并列列举用 `unordered_items=true`**：当某一个空的答案本身是多个并列项（如「三大法宝是（  ）」，空内填「统一战线、武装斗争、党的建设」），在该 `blanks[i]` 上设 `unordered_items=true`，代码按集合相等比对，忽略顺序。注意这与 `blanks_unordered` 是两个不同层级。
6. `accept` / `tokens` 同样按空对应：每个 `blanks[i]` 只写该空的候选与要点。

---

## 六、关键词（tokens）硬规则

1. `tokens` 必须是**完整词**，长度 **≥2 个字**。禁止把口诀缩写、首字、代号直接写成 token。
2. **禁止直接用口诀缩写**。例如「三大法宝」口诀「统、武、党」必须扩写为完整词：
   - 错误：`["统", "武", "党"]`
   - 正确：`["统一战线", "武装斗争", "党的建设"]`
3. `accept` 用于写常见同义/简称/别称（如 `"中共一大"`、`"一大"`、`"中国共产党第一次全国代表大会"`），它们作为整串候选参与匹配；`tokens` 写不可省略的核心要点。
4. 关键要点必须设 `required=true`：凡属于「答不出就判错」的核心要点，在 `rubric.points` 中设 `required=true`。代码要求**所有 required 要点全部命中**。
5. 客观简答题 `pass_ratio` 默认 **0.8**（与代码 `kDefaultPassRatio = 0.8` 一致）。非必要不要改；若题目要点较少、要求较宽可适度下调，但不得为 0 或 >1。
6. 命中判定是「包含」关系：用户答案中**包含**该 token（归一化后）即算命中；多写不扣分。因此 tokens 要写得足够具体，避免过短词误命中。

---

## 七、客观 / 主观简答判定标准

| 判定 | `answer_mode` | `rubric` | 标准 | 例子 |
| --- | --- | --- | --- | --- |
| 客观简答 | `objective` | 必须给出，points 非空 | 有**唯一确定的要点集合**，答题方向固定，可用关键词集合判断是否覆盖 | 「新民主主义革命的三大法宝是什么？」「简述光合作用暗反应的两个阶段」 |
| 主观简答 | `subjective` | 可省略或为 null | 开放论述、观点评价、材料分析，答案没有唯一要点集，依赖人工判断 | 「结合材料谈谈你对民主政治建设路径的看法」「如何看待该技术的影响」 |

补充规则：

1. 选择题 / 多选题 / 判断题不需要 `answer_spec`，走整串精确比对或多选集合比对。
2. 填空题用 `blanks` 结构，不需要 rubric；`answer_mode` 可写 `objective`。
3. 计算题若答案唯一（数值/公式确定），可写 `answer` 走整串归一化比对；步骤给分场景请写 `needs_review=true` 交由人工。
4. 同一题若有多个可接受结论，优先用 `accept` 列举，而不是把 `answer_mode` 改成 `subjective` 逃避判分。

---

## 八、答案文本规范化

**源文本要求（输出前必须自查）：**

1. 不得残留 OCR/排版噪声：前导句点（`.统一战线`）、多余空格、页眉页脚、题号、换行残留。
2. 书名号、引号必须成对正确：**不得缺书名号**（如 `xxx 一文` 应为 `《xxx》一文`），弯引号也要成对。
3. **不得用汉字「一」（U+4E00）当破折号**；破折号统一用 `—`（U+2014）或直接改写句子。
4. 数字与单位之间不要插入空格；中文标点统一用全角。

**App 会自动归一化**（`normalizeGradeText`），但不要依赖它修复源文本：

- 全角 → 半角（ASCII 全角区 U+FF01–U+FF5E 减 0xFEE0；U+3000 → 空格）；
- 英文字母统一转小写；
- 连续空白折叠为单个空格；
- 去掉首尾标点/括号/引号等边缘字符（`_kEdgeChars` 集合）；
- 破折号类字符（含汉字「一」）统一为 `-`；
- 数字单位等价：`周年纪念日` → `周年`（如 `70周年纪念日` ≈ `70周年`）。

> 归一化只用于**判分比对**，不会改写题库里的 `answer` 原文。源文本脏会直接影响人工阅读与复核。

---

## 九、空答案题

1. 当原题没有答案（或答案缺失/无法识别）时：
   - `answer` 写 `""`（空字符串）；
   - `needs_review` 必须为 `true`；
   - `review_note` 写明原因，例如 `"原图答案区域空白，待人工补录"`。
2. App 行为：
   - 该题会被**置顶标记「答案待补」**（`needs_review` / `flagged_for_review` 落在 `generation_meta` 中）；
   - 练习抽题走 `requireAnswer` 过滤（`answer IS NOT NULL AND TRIM(answer) <> ''`），空答案题**被排除，不会进入抽题**；
   - 导入后需人工补录答案并复核，再视情况清除 `needs_review`。
3. 注意：`needs_review`、`review_note`、`flagged_for_review` 存在 `generation_meta` JSON 中，不是 questions 表的独立列。

---

## 十、导入路径（本地口径，云端端点已废弃）

### 10.1 废弃端点（不要再写进提示词）

| 旧端点 | 状态 |
| --- | --- |
| `POST /questions/import` | **已废弃** |
| `POST /questions` | **已废弃** |
| `PATCH /questions/:id/mastery` | 仅作为掌握度三态语义的参考，导入流程**不调用** |

本 App 导入为纯本地流程：`importQuestionsLocally` 解析文件 → 去重 → 单事务写本地 SQLite；数据库不可用时直接报错，**不会回退云端**。`previewImportLocally` 只做解析与去重预演，不写库。

### 10.2 科目模式 from_file / uniform

- `from_file`：使用文件中题目自带的 `subject` 字段。
- `uniform`：忽略文件内科目，统一指定一个科目（界面选择/参数 `subjectId`）。
- 优先级：`uniform` 指定的科目 > 界面兜底科目 > 文件中的 `subject`（注意代码不读 `subject_name`）。
- 文件未声明科目名或匹配不到现有科目时，走**未分类兜底**（见 10.3）。

### 10.3 科目三档匹配（exact > contains > contained，同档取最短）

匹配时先对科目名做归一化（trim、折叠内部空白、转小写），然后按以下优先级查找现有科目：

1. **exact**：文件科目名与库中科目名完全相等；
2. **contains**：库中科目名包含文件科目名（库中名更长）；
3. **contained**：文件科目名包含库中科目名（库中名更短）。

规则：**低档位命中优先于高档位**（exact 最优），**同一档位内取最短的库中科目名**，避免误配到更长、更具体的科目。

**未匹配兜底**：三档都未命中时，自动使用/创建名为 **`未分类`** 的科目，题目落到该科目下，并记录为缺失科目；绝不丢弃题目、绝不自动新建用户写的科目名。

### 10.4 考点按 `/` 拆层、最多 3 层

- 考点写在 `node` 字段（也接受 `knowledge_node`/`knowledgeNode`）：可为字符串，用 `/`（半角/全角 `／`均可）拆层，也可为 `{"title":...,"path":[...]}` 对象；**不支持裸数组 List**（会被当成字符串拆出 `[A, B, C]` 式的错误标题）；
- 逐段 trim、去空段、压缩连续空白；
- **最多 3 层**，超过 3 层的段被丢弃；
- 单层标题**代码硬上限 40 个 code point**（按 Unicode 码点计，不是 UTF-16 长度），超出截断；
- 缺失的考点节点会在对应科目下**逐层自动创建**，无需预先存在。

### 10.5 题型白名单（本地实现）

`choice`、`multi`、`judge`、`fill`、`calculation`、`short_answer`、`subjective`、`essay`、`material`。

常见中文别名会被归一：`单选/单选题/选择题→choice`、`多选/多选题→multi`、`判断/判断题→judge`、`填空/填空题→fill`、`计算/计算题→calculation`、`简答/简答题→short_answer`、`论述/论述题→essay`、`材料/材料题→material`、`主观/主观题→subjective`。不在白名单且无法归一的题型视为识别失败，`needs_review` 应置 true。

---

## 十一、与代码常量对齐

| 项 | 代码硬上限/默认 | 文档建议值 | 说明 |
| --- | --- | --- | --- |
| 考点单层标题长度 | **40 code points**（`_kMaxNodeTitleLength`） | **≤10 字** | 代码会在 40 码点处截断；建议 ≤10 字便于展示与复习 |
| 考点层数 | **3 层**（`_kMaxNodeDepth`） | 2–3 层 | 超过 3 层直接丢弃 |
| `tags` 数量 | **10 个**（导入器 `_normalizeTags` 截断） | **0–4 个** | 建议用少量高价值标签 |
| `pass_ratio` 默认 | **0.8**（`kDefaultPassRatio`） | 0.8 | 越界回退 0.8 |
| 题型白名单 | 9 种（见 10.5） | 只用白名单值 | 别名由代码归一 |
| `answer_mode` 默认 | `subjective` | 客观题显式写 `objective` | — |
| `review_status` 默认 | `pending` | 一律显式写 `pending` | — |

> 「代码硬上限」是程序强制行为，「文档建议值」是给 AI 的生成规范；二者不同时以代码为准，但 AI 输出应遵循建议值。

---

## 十二、完整 Few-shot（3 例）

### 例 1：多空填空（位置固定，三空不可互换）
题目原文：新民主主义革命的三大法宝是（  ）、（  ）和（  ）。

```json
{
  "type": "fill",
  "stem": "新民主主义革命的三大法宝是（  ）、（  ）和（  ）。",
  "subject": "政治",
  "node": "毛泽东思想/新民主主义革命理论/三大法宝",
  "answer": "统一战线 | 武装斗争 | 党的建设",
  "analysis": "三大法宝为统一战线、武装斗争、党的建设，三者相互联系。",
  "difficulty": "easy",
  "tags": ["三大法宝"],
  "needs_review": false,
  "answer_spec": {
    "answer_mode": "objective",
    "blanks": [
      {"canonical": "统一战线", "accept": ["统一战线政策"], "tokens": ["统一战线"], "unordered_items": false},
      {"canonical": "武装斗争", "accept": ["武装斗争道路"], "tokens": ["武装斗争"], "unordered_items": false},
      {"canonical": "党的建设", "accept": ["党的自身建设"], "tokens": ["党的建设"], "unordered_items": false}
    ],
    "blanks_unordered": false,
    "rubric": null,
    "review_status": "pending"
  }
}
```

要点：`answer` 用 ` | ` 分成 3 段，与题干 3 个 `（  ）` 一致；按位置对应 3 个 `blanks`；`blanks_unordered=false`。

### 例 2：单空列举（无序，`unordered_items=true`）

题目原文：新民主主义革命的三大法宝是（  ）。

```json
{
  "type": "fill",
  "stem": "新民主主义革命的三大法宝是（  ）。",
  "subject": "政治",
  "node": "毛泽东思想/新民主主义革命理论/三大法宝",
  "answer": "统一战线、武装斗争、党的建设",
  "analysis": "答题时三项顺序可任意。",
  "difficulty": "easy",
  "tags": ["三大法宝"],
  "needs_review": false,
  "answer_spec": {
    "answer_mode": "objective",
    "blanks": [
      {
        "canonical": "统一战线、武装斗争、党的建设",
        "accept": ["统一战线、武装斗争、党的建设三大法宝"],
        "tokens": ["统一战线", "武装斗争", "党的建设"],
        "unordered_items": true
      }
    ],
    "blanks_unordered": false,
    "rubric": null,
    "review_status": "pending"
  }
}
```

要点：只有一个空，空内并列三项；`unordered_items=true` 让代码按集合相等比对，忽略书写顺序；`blanks_unordered` 保持 false（不涉及多空互换）。

### 例 3：客观简答（`rubric` + `required`）

题目原文：简述新民主主义革命的三大法宝及其关系。

```json
{
  "type": "short_answer",
  "stem": "简述新民主主义革命的三大法宝及其关系。",
  "subject": "政治",
  "node": "毛泽东思想/新民主主义革命理论/三大法宝",
  "answer": "统一战线、武装斗争、党的建设；三者相互联系、共同构成革命胜利的重要法宝。",
  "analysis": "三大法宝相互依存，统一战线和武装斗争是基本武器，党的建设是掌握武器的组织保障。",
  "difficulty": "medium",
  "tags": ["三大法宝", "简答题"],
  "needs_review": false,
  "answer_spec": {
    "answer_mode": "objective",
    "blanks": [],
    "blanks_unordered": false,
    "rubric": {
      "points": [
        {"key": "统一战线", "tokens": ["统一战线"], "required": true},
        {"key": "武装斗争", "tokens": ["武装斗争"], "required": true},
        {"key": "党的建设", "tokens": ["党的建设"], "required": true},
        {"key": "相互关系", "tokens": ["相互联系", "相互关系"], "required": false}
      ],
      "pass_ratio": 0.8
    },
    "review_status": "pending"
  }
}
```

要点：`type=short_answer` 属题型层（`is_subjective=true`），`answer_mode=objective` 属判分层；三个核心要点 `required=true`，关系描述为可选要点；`pass_ratio=0.8`；`review_status=pending`（需人工审核后才启用自动判分）。

---

## 十三、常见坑

1. 用口诀缩写当 `tokens`（「统/武/党」）→ 必须写完整词。
2. 多空答案不分段或段数与 `（  ）` 数量不一致 → 退化单输入 + 人工判定。
3. 把「空内并列列举」误设成 `blanks_unordered=true` → 应设该 `blanks[i].unordered_items=true`。
4. 混淆 `is_subjective` / `answer_mode` / `needs_review` / `review_status` → 见第三节。
5. AI 直接写 `review_status="approved"` → 一律 `pending`。
6. 源答案残留噪声（缺书名号、前导句点、用「一」当破折号）→ 见第八节。
7. 空答案题忘记 `needs_review=true` / `review_note` → 见第九节。
8. 考点路径超过 3 层或单层超过 40 码点 → 会被截断/丢弃。
9. 字段键名带空格或用 camelCase 之外的写法 → 键名不得带空格，统一 snake_case。
10. 输出带代码围栏、尾随逗号或 BOM → 违反输出硬约束。

---

## 附录：字段与代码逐项核对表

> 本表逐项列出字段名、真实取值/枚举、默认值、源码位置（file:line），并区分「代码硬上限」与「文档建议值」。源码均位于 `D:\DSH\TillRoads\tillroad_app\lib\local\` 下。

### A. `answer_spec` 与判分字段

| 字段名 | 真实取值或枚举 | 默认值 | 源码位置(file:line) | 代码硬上限 | 文档建议值 |
| --- | --- | --- | --- | --- | --- |
| `answer_spec` | Map/JSON 对象；解析失败降级为空 Map | `{}`（落库时为空则写 NULL） | `dao/question_dao.dart:60`, `dao/question_dao.dart:92`, `dao/question_dao.dart:133`, `dao/question_dao.dart:170` | — | AI 生成时显式给出 |
| `answer_spec.answer_mode` | `objective` / `subjective` | `subjective` | `grading_engine.dart:220-221`, `grading_engine.dart:231` | — | 客观题显式写 `objective` |
| `answer_spec.blanks` | `List<BlankSpec>` | `[]` | `grading_engine.dart:204`, `local_import.dart:491-496` | — | 按空数逐项给出 |
| `blanks[].canonical` | string | `''`（读取回退 `answer`→`''`） | `grading_engine.dart:110-112` | — | 必写完整标准答案 |
| `blanks[].accept` | `List<String>` | `[]` | `grading_engine.dart:110`, `grading_engine.dart:129` | — | 写常见同义/简称 |
| `blanks[].tokens` | `List<String>` | `[]` | `grading_engine.dart:110`, `grading_engine.dart:446-461` | 每个 token ≥2 字（文档规则） | 完整词，禁口诀缩写 |
| `blanks[].unordered_items` | bool | `false` | `grading_engine.dart:129`, `grading_engine.dart:137`, `grading_engine.dart:434-439` | — | 单空并列列举时设 true |
| `answer_spec.blanks_unordered` | bool | `false` | `grading_engine.dart:233`, `grading_engine.dart:242`, `grading_engine.dart:555-556` | — | 仅多空语义可互换时设 true |
| `answer_spec.rubric` | `RubricSpec` 或 null | `null` | `grading_engine.dart:204`, `grading_engine.dart:231-235` | — | 客观简答必给 |
| `rubric.points` | `List<RubricPoint>` | `[]` | `grading_engine.dart:170`, `grading_engine.dart:173` | — | points 非空 |
| `rubric.points[].key` | string | `''`（读取 `m['key'] ?? ''`） | `grading_engine.dart:142-144` | — | 必写要点名 |
| `rubric.points[].tokens` | `List<String>` | `[]` | `grading_engine.dart:142`, `grading_engine.dart:629` | 每个 token ≥2 字（文档规则） | 完整词 |
| `rubric.points[].required` | bool | `false` | `grading_engine.dart:146`, `grading_engine.dart:158`, `grading_engine.dart:638-643` | — | 核心要点设 true |
| `rubric.pass_ratio` | number，`0 < r <= 1` 生效 | **0.8**（`kDefaultPassRatio`） | `grading_engine.dart:18`, `grading_engine.dart:170-199`, `grading_engine.dart:775` | 越界/非法回退 0.8 | 0.8 |
| `answer_spec.review_status` | `pending` / `approved` / `rejected` | `pending` | `grading_engine.dart:220`, `grading_engine.dart:235`, `grading_engine.dart:244` | 仅 `approved` 视为通过 | AI 一律 `pending` |
| `answer_spec.fingerprint` | FNV-1a(jsonEncode(toJson())) | 由内容计算 | `grading_engine.dart:204` 起（fingerprint getter） | — | 无需输出 |

### B. 题目层字段

| 字段名 | 真实取值或枚举 | 默认值 | 源码位置(file:line) | 代码硬上限 | 文档建议值 |
| --- | --- | --- | --- | --- | --- |
| `type` | 白名单 9 种：`choice`,`multi`,`judge`,`fill`,`calculation`,`short_answer`,`subjective`,`essay`,`material` | null（识别失败） | `local_import.dart:92`, `local_import.dart:962-966` | 仅白名单+别名 | 使用白名单值 |
| `is_subjective` | bool（由 `type` 推导） | `false` | `local_import.dart:144`, `local_import.dart:839`, `dao/question_dao.dart:83`, `dao/question_dao.dart:129`, `dao/question_dao.dart:164`, `local_schema.dart:326` | — | `short_answer` 仍为 true |
| `needs_review` | bool / 字符串 `'true'` | `false` | `local_import.dart:22`, `local_import.dart:766`, `local_import.dart:826`, `local_import.dart:829` | — | 不确定/空答案时 true |
| `review_note` | string（落 `generation_meta`） | 无 | `local_import.dart:758`, `local_import.dart:828` | — | 写明复核原因 |
| `flagged_for_review` | bool（落 `generation_meta`） | 无 | `local_import.dart:829` | — | 由 needs_review 触发 |
| `answer` | string；多空按 `\|` 切分 | 空→NULL | `local_import.dart:746`, `local_import.dart:1023-1030`, `dao/question_dao.dart:99`, `dao/question_dao.dart:887-889` | — | 多空用 ` \| ` 分隔 |
| `difficulty` | `easy` / `medium` / `hard` | null | `local_import.dart:760`, `local_import.dart:1036-1041` | — | 使用枚举值 |
| `tags` | `List<String>` | `[]` | `local_import.dart:761`, `local_import.dart:1043`, `local_schema.dart:325` | **10 个** | 0–4 个 |
| `node` | string（按 `/` 拆）或 `{title, path:[...]}` 对象；别名 `knowledge_node`/`knowledgeNode`；亦可用 `source_knowledge_node_id`/`knowledge_node_id` 按文件内节点表翻译。**不支持裸数组 List** | 无 | `local_import.dart:794-813`, `local_import.dart:1112-1141`, `local_import.dart:757` | **3 层**；单层 **40 code points** | 2–3 层；单层 ≤10 字 |
| `mastery` | nullable int：NULL=未标记 / 1=已掌握 / 0=未掌握 | `NULL` | `local_schema.dart:324`, `dao/question_dao.dart:645`, `dao/question_dao.dart:709-731` | 三态 | AI 不写 |
| `generation_meta` | JSON 字符串（含 needs_review/review_note/…） | `{}` | `dao/question_dao.dart:132`, `dao/question_dao.dart:1667` | — | — |

### C. 导入流程常量

| 字段名 | 真实取值或枚举 | 默认值 | 源码位置(file:line) | 代码硬上限 | 文档建议值 |
| --- | --- | --- | --- | --- | --- |
| 科目模式 | `from_file` / `uniform` | `from_file` | `local_import.dart:59`, `local_import.dart:62`, `local_import.dart:2176`, `local_import.dart:2194` | — | 按场景选择 |
| 未分类兜底科目名 | `未分类` | `未分类` | `local_import.dart:71`, `local_import.dart:1343-1353`, `local_import.dart:2431` | — | 未匹配必走兜底 |
| 科目匹配档位 | `exact` > `contains` > `contained` | — | `local_import.dart:1183`, `local_import.dart:1194-1216`, `local_import.dart:1422-1430` | — | 同档取最短 |
| 空答案抽题过滤 | `answer IS NOT NULL AND TRIM(answer) <> ''` | `requireAnswer=false` | `dao/question_dao.dart:884-889`, `dao/question_dao.dart:951-954` | — | 空答案题排除抽题 |
| 归一化函数 | `normalizeGradeText`：全半角/小写/空白/边缘标点/破折号/周年纪念日 | — | `grading_engine.dart:23-39`, `grading_engine.dart:42-76` | — | 源文本仍须规范 |
| `kLocalSchemaVersion` | int | `9` | `local_schema.dart:32` | — | — |

### D. 用户描述与代码实际不一致之处（必须在核对表中标注）

| 用户描述 | 代码实际 | 处理 |
| --- | --- | --- |
| 「客观简答 `pass_ratio` 默认 0.8」 | 一致：`kDefaultPassRatio = 0.8`（`grading_engine.dart:18`），越界回退 0.8 | 文档按 0.8 写 |
| 「多空用 ` \| ` 分隔」 | 代码按纯 `'\|'` 切分（`grading_engine.dart:504`），前后空格由 `normalizeGradeText` trim；带空格写法可用但非代码强制 | 文档保留 ` \| ` 作为生成规范，并注明代码实际按 `\|` |
| 「考点每层长度上限 40 code points，建议 ≤10 字」 | 代码硬上限 40 码点（`local_import.dart:156`）；10 字为文档建议值 | 核对表分列「代码硬上限 40」「文档建议值 ≤10 字」 |
| 「tags 建议 0–4，代码上限 10」 | 一致：导入器截断到 10（`local_import.dart:1043`） | 核对表分列两值 |
| 「App 会置顶『答案待补』并排除抽题」 | 排除抽题由 `requireAnswer` SQL 条件实现（`dao/question_dao.dart:887-889`）；「置顶」由 needs_review/flagged_for_review 落 `generation_meta` 支持，非 questions 独立列 | 第九节注明落在 generation_meta |
| 「`is_subjective` 属题型层，`short_answer` 仍 true」 | 一致：`_kSubjectiveTypes` 含 `short_answer`（`local_import.dart:144`） | 第三节明确 |
| 「`node` 可写裸数组 `["A","B","C"]`」 | 代码只支持 Map（`_nodePathOf`，`local_import.dart:1112-1141`）或 String（`_splitNodePath`，`local_import.dart:1115`）；裸 List 走 `_trim` 的 `toString().trim()` 分支（`local_import.dart:757`）得到 `[A, B, C]`，按 `/` 拆后成为错误标题（`local_import.dart:794-813`） | 全部示例改为 `node: "A/B/C"` 字符串写法；2.1 / 10.4 / 附录 B 均标注「不支持裸数组 List」 |
