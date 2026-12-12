// server/repositories/questions.mjs
// 题路 TillRoad · BE-02：questions（题库）仓储
//
// 与四表仓储同形：首参 client（供调用方在 withTransaction 内使用）、乐观锁、软删。
// 差异只有一处：questions 有 content_hash 业务唯一键（schema 上**没有** UNIQUE 约束，
//   见 REVIEW-NOTES §8「四表无业务唯一约束」的同类问题），所以查重必须在仓储层做，
//   且必须与写入在同一事务里 —— 否则两个并发导入同一份文件会双双通过查重。
//
// import 方向说明：本模块从 core/index.mjs 取 normalizeQuestionText，不重复实现归一化。
//   同一道题在 schema.sql（normalize_question_text）、Node 规则层、导入管线里
//   必须算出同一个 hash，只允许有一处归一化实现。

import {
  archiveWithVersion,
  duplicateError,
  findDuplicate,
  insertRow,
  listRows,
  pageParams,
  queryMany,
  queryOne,
  requireRow,
  selectRow,
  toJsonbParam,
  updateWithVersion,
} from './_common.mjs';
import { normalizeQuestionText } from '../../core/index.mjs';
import { masteryFilterClause, masteryStateFilterClause } from './question_mastery.mjs';
import { hiddenFilterClause } from './question_hidden.mjs';

export const TABLE = 'questions';

// 可写列白名单（INSERT 与 UPDATE 共用）：
//   * 不含 id / created_at / updated_at / version / deleted_at（系统列）；
//   * content_hash 在列内（NOT NULL 且无 DEFAULT），但**只能由 create/update 内部计算**，
//     调用方传什么都会被覆盖 —— 见 computeHash 的用法。
export const WRITABLE_COLUMNS = Object.freeze([
  'source',
  'subject_id',
  'knowledge_node_id',
  'type',
  'stem',
  'options',
  'answer',
  'analysis',
  'formula_text',
  'difficulty',
  'tags',
  'generation_meta',
  'content_hash',
  'asset_refs',
  'is_subjective',
  // 归属用户（m17431）：NULL = 公共题（seed / 系统题），非 NULL = 用户私有题。
  // 查重与组卷抽题都按这一列分域，见 findHashConflict 的注释。
  'owner_user_id',
  // ★ m40118：官方题标记。与 owner_user_id 配套出现，但**不进 UPDATE_COLUMNS**：
  //   归属变动只能由服务端建题时按 owner 推导，不允许客户端 PATCH 翻标记。
  //   列顺序必须与 create() 的 VALUES 严格一一对应（insertRow 按位置绑定）。
  'is_official',
  // 导入批次（m31124）：batch_id / import_filename / imported_at。
  // 由导入管线写入，手动建题与历史数据为 NULL。
  // ★ 这三列**不进 UPDATE_COLUMNS**（见下方），只能由导入流程在 INSERT 时带上。
  'batch_id',
  'import_filename',
  'imported_at',
]);

/**
 * 导入批次档案列（m31124）。
 *
 * 为什么单拎一个常量：这些列**只能由导入流程在 INSERT 时写入**，
 * 手工建题、PATCH 编辑都不应该碰它们（"哪次导入的" 是档案属性，不是可编辑字段）。
 * UPDATE_COLUMNS 显式排除之；create() 仍通过 INSERT_COLUMNS 带上。
 */
const BATCH_COLUMNS = Object.freeze(['batch_id', 'import_filename', 'imported_at']);

/**
 * UPDATE 允许列（乐观锁）。
 *
 * 刻意**不含** owner_user_id：归属是「谁导进来的」，只能由服务端按 token 决定，
 * 不允许客户端 PATCH 把它改成别人的 id（否则就能「认领」别人的题）。
 * 同样不含 BATCH_COLUMNS：批次档案不随编辑变动。
 */
const UPDATE_COLUMNS = Object.freeze(
  WRITABLE_COLUMNS.filter(
    (c) => c !== 'owner_user_id' && c !== 'is_official' && !BATCH_COLUMNS.includes(c),
  ),
);

const INSERT_COLUMNS = Object.freeze([...WRITABLE_COLUMNS]);

/**
 * 一题的 content_hash。
 *
 * 复用 core/index.mjs 的 normalizeQuestionText：全角标点归一、顿号→逗号、
 * 去空白、选项稳定排序后 sha256。所以「选项顺序不同、标点全半角不同」的同一道题
 * 会得到同一个 hash —— 这正是 AC-Q-02 要的「同 hash 提示合并」。
 *
 * 导出它的原因：server/import/dedupe.mjs 也要用同一个定义，不能各写一份。
 */
export function contentHashOf(question = {}) {
  return normalizeQuestionText(
    question.stem ?? '',
    question.options ?? null,
    question.formula_text ?? question.formula ?? null,
  );
}

/**
 * 409：content_hash 已存在。
 *
 * 为什么不用 duplicateError 默认的 code='conflict'：
 *   客户端需要对「导入去重」做专门提示（跳过这题 / 查看已有题），
 *   与「改名撞名」这类冲突的处理动作不同。所以 body.error 用 DUPLICATE_QUESTION
 *   这个稳定令牌，其余字段（field/current/incoming/resolution）保持与
 *   duplicateError 完全一致，客户端不必为它写第二套解析。
 */
function duplicateQuestionError(current, incoming) {
  const err = duplicateError('content_hash', current, incoming);
  err.code = 'DUPLICATE_QUESTION';
  err.body = { ...err.body, error: 'DUPLICATE_QUESTION' };
  return err;
}

/**
 * 查同 hash 的未软删行（返回整行，便于 409 body 里带上已有题让客户端展示）。
 *
 * ★ m17431：查重**按 owner 分域**。
 *   - ownerUserId 非空（用户导入的题）：只在**该用户自己**的题里查重
 *     `owner_user_id = $2`。这样用户 A 导入过的题，用户 B 导入同一份文件不会
 *     被判重 —— 否则题库就变成「第一个人的题库」。
 *   - ownerUserId 为空（公共题 / seed 数据）：只在公共题里查重
 *     `owner_user_id IS NULL`；公共题不参与用户去重。
 *   - 公共题对所有用户可见，所以用户导入的题与公共题同 hash 也不算重复
 *     （用户可以有自己的副本，组卷时抽到哪份都不影响正确性）。
 */
async function findHashConflict(client, contentHash, ownerUserId = null) {
  const sql = ownerUserId
    ? `SELECT * FROM ${TABLE}
        WHERE content_hash = $1 AND deleted_at IS NULL AND owner_user_id = $2`
    : `SELECT * FROM ${TABLE}
        WHERE content_hash = $1 AND deleted_at IS NULL AND owner_user_id IS NULL`;
  const params = ownerUserId ? [contentHash, ownerUserId] : [contentHash];
  return findDuplicate(client, sql, params);
}
/**
 * 建题。
 *
 * 调用方（导入端点 / 手动建题）需已用 core/validators.mjs 校验过枚举与必填，
 * 本模块只做「DB 才能判定」的事：查重、FK 存在性（交给 PG 的 23503）、写入。
 *
 * 必须在 withTransaction 内调用：查重与插入要同一事务，
 * 否则并发导入同一份文件会有两条同 hash 记录。
 */
export async function create(client, input = {}) {
  if (!input.source) throw new TypeError('questions.create: source 必填');
  if (!input.type) throw new TypeError('questions.create: type 必填');
  if (!input.stem || String(input.stem).trim() === '') {
    throw new TypeError('questions.create: stem 必填');
  }

  const contentHash = contentHashOf(input);

  // owner_user_id 由调用方（导入路由）传入，且只认 token 映射出来的 userId，
  // 不信任请求体里的 user_id（m17431 A4）。
  const ownerUserId = input.owner_user_id ?? null;
  const dup = await findHashConflict(client, contentHash, ownerUserId);
  if (dup) {
    throw duplicateQuestionError(dup, { content_hash: contentHash, stem: input.stem });
  }
  const values = [
    input.source,
    input.subject_id ?? null,
    input.knowledge_node_id ?? null,
    input.type,
    input.stem,
    input.options ?? null,
    input.answer ?? null,
    input.analysis ?? null,
    input.formula_text ?? null,
    input.difficulty ?? null,
    input.tags ?? null,
    input.generation_meta ?? null,
    contentHash,
    input.asset_refs ?? null,
    // 列 NOT NULL DEFAULT false：显式给值，不依赖 DEFAULT（与四表仓储的 status 同处理）
    input.is_subjective ?? false,
    // 归属：NULL = 公共题。列可空（不设 NOT NULL），公共题必须是 NULL。
    ownerUserId,
    // ★ m40118：与 0008 回填同口径——公共题(owner NULL)=官方题，私有题=非官方。
    //   必须显式写：否则 ownerless 写入 DEFAULT false 会让 scope=official 永远查不到。
    //   调用方传值不可信，永远按 owner 推导（与 owner_user_id 只认 token 同口径）。
    ownerUserId === null,
    // 导入批次档案（m31124）：手动建题传空，导入管线带值。
    input.batch_id ?? null,
    input.import_filename ?? null,
    input.imported_at ?? null,
  ];

  return insertRow(client, TABLE, INSERT_COLUMNS, values);
}

/** 按主键读（软删行视为不存在 -> 404）。 */
export async function getById(client, id) {
  return requireRow(client, TABLE, id);
}

/**
 * ★ m26090（R3）：按主键读，**包含软删行**。
 *
 * 用途：恢复软删的题时必须先读到那行墓碑，否则「恢复」这一步永远 404。
 * 只在恢复流程里用；其它读路径仍走 getById（软删 = 不存在）。
 */
export async function getByIdIncludingDeleted(client, id) {
  return selectRow(client, TABLE, id, { includeDeleted: true });
}

/** 列某科目的题（分页，稳定排序）。 */
/**
 * 列某科目的题（分页，稳定排序）。
 *
 * ★ m17431：加 ownerUserId 后按域过滤 ——
 *   - ownerUserId 非空：只看「公共题 + 该用户自己的题」，别人的私有题不可见；
 *   - ownerUserId 为空（未鉴权的内部调用）：不加 owner 过滤（保持旧行为）。
 */
export async function listBySubject(client, subjectId, { limit, offset, ownerUserId } = {}) {
  const p = pageParams({ limit, offset });
  const where = ['subject_id = $1', 'deleted_at IS NULL'];
  const params = [subjectId];
  if (ownerUserId) {
    params.push(ownerUserId);
    where.push(`(owner_user_id IS NULL OR owner_user_id = $${params.length})`);
  }
  return listRows(client, TABLE, where, params, p);
}

/** 列某知识点下的题（分页）。知识点为空时前端多半会退回到按科目列。 */
/**
 * 列某知识点下的题（分页）。知识点为空时前端多半会退回到按科目列。
 * owner 过滤口径同 listBySubject。
 */
export async function listByKnowledgeNode(
  client,
  knowledgeNodeId,
  { limit, offset, ownerUserId } = {},
) {
  const p = pageParams({ limit, offset });
  const where = ['knowledge_node_id = $1', 'deleted_at IS NULL'];
  const params = [knowledgeNodeId];
  if (ownerUserId) {
    params.push(ownerUserId);
    where.push(`(owner_user_id IS NULL OR owner_user_id = $${params.length})`);
  }
  return listRows(client, TABLE, where, params, p);
}

/**
 * 列某个用户可见的全部题（题库列表页用）。
 *
 * ★ m40118：可见集合由 `ownerMode` 决定（题库页的 scope 切换）：
 *   * 'official' → 只有官方题（is_official = true），与用户无关；
 *   * 'owned'    → 只有「我的题」（owner_user_id = 我 且 is_official = false）；
 *   * 'all'      → 官方题 + 我的题（别人的私有题一条不出）；
 *   * 未传       → m17431 的老口径：公共题（owner_user_id IS NULL）+ 我的题。
 *                 /subjects/:id/questions 与练习抽题仍走这条，不能改语义。
 * 只读端点，不含 answer / analysis 的剔除 —— 那由路由层做。
 */
export async function listVisible(
  client,
  {
    limit,
    offset,
    ownerUserId,
    subjectId,
    knowledgeNodeId,
    q,
    mastered,
    /// ★ m31635：三态掌握度（`mastered` / `unmastered` / `unmarked`）。
    ///
    /// 与旧参数 [mastered] 共存：`masteryState` 优先级更高（它多一个 `unmarked`
    /// 态，旧参数表达不了）。两者都给时只看 `masteryState`，避免两套语义打架。
    masteryState,
    /// ★ m31635：题型多选。路由层已把 `choice,multi` 拆成数组；
    /// 空数组 / 未传都不加条件（保持旧行为）。
    types,
    includeHidden,
    batchId,
    /// ★ m40118：题库 scope 的高层口径：'official' | 'owned' | 'all'。
    ///   未传时保持 m17431 老口径（公共题 + 我的题）。
    ownerMode,
    /// ★ m40118：直接按 `is_official` 列过滤（true/false）。
    ///   只在没给 [ownerMode] 时生效 —— 给了 ownerMode 时它的口径已蕴含该条件，
    ///   再拼一遍会变成 `is_official = true AND is_official = true` 这种噪音。
    isOfficial,
    orderBy,
  },
) {
  const p = pageParams({ limit, offset });
  const where = ['deleted_at IS NULL'];
  const params = [];
  // m31124：按导入批次过滤（题库管理页的「导入批次」下拉用）。
  //   batch_id 为 NULL 的题（手动建题 / 历史数据）永远不会命中具体批次，
  //   这正是需求 C3 要的行为：选中具体批次时不显示手动建的题。
  if (batchId) {
    params.push(batchId);
    where.push(`batch_id = $${params.length}`);
  }
  if (subjectId) {
    params.push(subjectId);
    where.push(`subject_id = $${params.length}`);
  }
  // ★ m31635：题型多选过滤。用 `= ANY($n::text[])` —— 数组参数一次比较，
  //   比 `type = 'a' OR type = 'b'` 拼接更稳（不会因逗号/引号注出 SQL）。
  //   types 已由路由层归一（去空白、去重、只留合法题型），空数组不加条件。
  if (Array.isArray(types) && types.length > 0) {
    params.push(types);
    where.push(`type = ANY($${params.length}::text[])`);
  }
  if (subjectId) {
    params.push(subjectId);
    where.push(`subject_id = $${params.length}`);
  }
  // m21780：考点过滤。前端题目选择器按考点筛题用。
  if (knowledgeNodeId) {
    params.push(knowledgeNodeId);
    where.push(`knowledge_node_id = $${params.length}`);
  }
  // m21780：题干关键字。参数化拼接进 ILIKE 模式，不拼进 SQL 字符串。
  // %% 由数据库侧做模糊匹配，这里只转义 LIKE 的元字符（\ % _），
  // 否则用户搜 "100%" 会变成通配符。（ESCAPE '\' 显式声明，不依赖默认行为。）
  if (q) {
    params.push(`%${escapeLikePattern(q)}%`);
    where.push(`stem ILIKE $${params.length} ESCAPE '\\'`);
  }
  // ★ m40118：题库 scope 三态口径（官方题 / 我的题 / 两者）。
  //   统一写在一个位置：后面的 hidden、mastery 子查询都用 `params.length + 1`
  //   算参数位，参数推入顺序必须稳定。
  //   * official → `is_official = true`，走部分索引 idx_q_official（created_at DESC）。
  //   * owned    → 归属自己**且**非官方：官主题即使 owner 是自己也归 official 档，
  //                否则同一道题会在两个 scope 里重复出现。
  //   * all      → 官方题 + 我的题；别人的私有题一条都不出。
  //   三种口径都只**收窄**可见集合，不会比老口径更宽。
  if (ownerMode === 'official') {
    where.push('is_official = true');
  } else if (ownerMode === 'owned') {
    // 没有 userId 就谈不上「我的题」：补一个恒假条件，
    // 绝不能让条件缺失把「整库私有题」漏出来（fail-closed）。
    if (ownerUserId) {
      params.push(ownerUserId);
      where.push(`owner_user_id = $${params.length} AND is_official = false`);
    } else {
      where.push('false');
    }
  } else if (ownerMode === 'all') {
    if (ownerUserId) {
      params.push(ownerUserId);
      where.push(`(is_official = true OR owner_user_id = $${params.length})`);
    } else {
      where.push('is_official = true');
    }
  } else {
    // 老参数：只按列过滤（不给 ownerMode 时才有意义，例如「只要官方题」的旁路查询）。
    if (typeof isOfficial === 'boolean') {
      where.push(isOfficial ? 'is_official = true' : 'is_official = false');
    }
    // m17431 老口径：公共题（owner_user_id IS NULL）+ 我的题。
    if (ownerUserId) {
      params.push(ownerUserId);
      where.push(`(owner_user_id IS NULL OR owner_user_id = $${params.length})`);
    }
  }
  // m26090：隐藏过滤（练习模式 R3）。
  //   公共题不能软删（不属于任何用户），用户只能「隐藏」——隐藏后不再出现在
  //   题库列表与练习抽题里，但题本身仍在公共题库里，别人照常看得到。
  // 用 NOT EXISTS 子查询（不是 JOIN），避免同一题因多行隐藏记录产生重复行。
  if (includeHidden !== true && ownerUserId) {
    const hFilter = hiddenFilterClause({
      userId: ownerUserId,
      tableAlias: 'questions',
      paramIndex: params.length + 1,
    });
    params.push(...hFilter.params);
    where.push(hFilter.clause);
  }
  // m25316 / ★ m31635：掌握状态过滤（练习模式 R2 + 题库多条件组合筛选）。
  //   masteryState（新，三态优先）：
  //     'mastered'   → 有标记且标为已掌握
  //     'unmastered' → 有标记且标为未掌握（不含从未标记过的题）
  //     'unmarked'   → 一行标记都没有（必须整个 NOT EXISTS 取反）
  //   旧参数 mastered（布尔）保留兼容：masteryState 缺省时才看它。
  // 用 EXISTS 子查询（不是 JOIN），避免同一题因多行标记产生重复行。
  const stateClause = masteryState
    ? masteryStateFilterClause({
        userId: ownerUserId,
        state: masteryState,
        tableAlias: 'questions',
        paramIndex: params.length + 1,
      })
    : typeof mastered === 'boolean' && ownerUserId
      ? masteryFilterClause({
          userId: ownerUserId,
          mastered,
          tableAlias: 'questions',
          paramIndex: params.length + 1,
        })
      : null;
  if (stateClause) {
    params.push(...stateClause.params);
    where.push(stateClause.clause);
  }

  // 题库列表默认「最新导入的排最前」—— 用户刚导入完要能立刻在第一屏看到自己导入的题。
  // 其余调用方（目前只有题库端点）可传 orderBy 覆盖。
  return listRows(client, TABLE, where, params, { ...p, orderBy: orderBy || 'created_at DESC, id DESC' });
}

/**
 * 把用户输入转成 LIKE 模式里的字面量：转义 `\`、`%`、`_`。
 *
 * 不转义的话搜「100%」会匹配一切、搜「a_b」会匹配「axb」。
 * 只处理这三个字符——因为调用方固定用 `ESCAPE '\'`。
 */
function escapeLikePattern(value) {
  return `${value}`.replace(/[\\%_]/g, (ch) => `\\${ch}`);
}

/**
 * 更新（乐观锁）。
 *
 * 若 patch 动了 stem / options / formula_text 中任一（即 hash 的输入），
 * 必须重算 content_hash 并重新查重 —— 改题干改到与库里另一道题一样，
 * 本质就是「制造重复题」，不能因为「只是改文字」就绕过唯一性。
 * 调用方传上来的 content_hash 一律忽略（由本函数计算），避免客户端写入与题干不符的 hash。
 *
 * 必须在 withTransaction 内调用（重算 hash + 查重 + 写入要同一事务）。
 */
export async function update(client, id, patch = {}, baseVersion) {
  const next = { ...(patch || {}) };
  delete next.content_hash;

  const stemChanged =
    Object.prototype.hasOwnProperty.call(next, 'stem') ||
    Object.prototype.hasOwnProperty.call(next, 'options') ||
    Object.prototype.hasOwnProperty.call(next, 'formula_text');

  if (stemChanged) {
    const current = await requireRow(client, TABLE, id);
    const merged = {
      stem: Object.prototype.hasOwnProperty.call(next, 'stem') ? next.stem : current.stem,
      options: Object.prototype.hasOwnProperty.call(next, 'options') ? next.options : current.options,
      formula_text: Object.prototype.hasOwnProperty.call(next, 'formula_text')
        ? next.formula_text
        : current.formula_text,
    };
    const contentHash = contentHashOf(merged);

    // 排除自己：只改标点导致 hash 变化时不该撞自己；hash 反而变回原值时也不该 409。
    // ★ m17431：查重按**这一行自己的归属**分域（公共题在公共题域里查，
    //   用户私有题在该用户域里查），避免改公共题时撞上别人的同名私有题。
    const ownerSql = current.owner_user_id
      ? 'AND owner_user_id = $3'
      : 'AND owner_user_id IS NULL';
    const dup = await findDuplicate(
      client,
      `SELECT * FROM ${TABLE}
        WHERE content_hash = $1 AND deleted_at IS NULL AND id <> $2 ${ownerSql}`,
      current.owner_user_id
        ? [contentHash, id, current.owner_user_id]
        : [contentHash, id],
    );
    if (dup) {
      throw duplicateQuestionError(dup, { content_hash: contentHash, stem: merged.stem });
    }
    next.content_hash = contentHash;
  }

  return updateWithVersion(client, {
    table: TABLE,
    id,
    baseVersion,
    patch: next,
    allowedColumns: UPDATE_COLUMNS,
  });
}

/** 软删（软删后同 hash 的题可以重新导入 —— 查重只看 deleted_at IS NULL）。 */
export async function archive(client, id, baseVersion) {
  return archiveWithVersion(client, { table: TABLE, id, baseVersion });
cvJ
}

/**
 * m26090 练习模式 R3：恢复软删的题。
 *
 * 语义：把 deleted_at 清回 NULL（题目回到题库列表里）。
 * version 由 questions 表上的 set_updated() 触发器自动 +1 ——
 * 所以恢复后拿到的 version 一定比删除时大，客户端的乐观锁基线不会错。
 *
 * 为什么不用 updateWithVersion：软删行不在 updateWithVersion 的 WHERE 里
 * （它恒带 deleted_at IS NULL），恢复是「把行从墓碑状态搬回来」，
 * 语义相反，用一条专门的 UPDATE 更直白。
 *
 * 只能恢复**自己的**题（归属门禁在路由层）。
 */
export async function restore(client, id) {
  const sql = `UPDATE ${TABLE} SET deleted_at = NULL
    WHERE id = $1 AND deleted_at IS NOT NULL
    RETURNING *`;
  return queryOne(client, sql, [id]);
}

/**
 * m26090：批量软删（自己的题）。
 *
 * 批量接口刻意**不带 version** —— 一次操作几十道题，让用户为每道题提供基线号
 * 既不现实也不友好。代价是批量操作不受乐观锁保护：极小概率下会覆盖别人
 * 同时做的修改（题库是个人资产，冲突概率远低于缺陷单）。
 * 单条删除仍然走 archiveWithVersion（严格乐观锁）。
 *
 * @returns {Promise<number>} 实际软删的行数
 */
export async function archiveBatch(client, ids, ownerUserId) {
  if (!Array.isArray(ids) || ids.length === 0) return 0;
  const sql = `UPDATE ${TABLE} SET deleted_at = now()
    WHERE id = ANY($1::uuid[]) AND deleted_at IS NULL AND owner_user_id = $2
    RETURNING id`;
  const rows = await queryMany(client, sql, [ids, ownerUserId]);
  return rows.length;
}

/**
 * m26090：批量恢复（自己的题）。
 *
 * @returns {Promise<number>} 实际恢复的行数
 */
export async function restoreBatch(client, ids, ownerUserId) {
  if (!Array.isArray(ids) || ids.length === 0) return 0;
  const sql = `UPDATE ${TABLE} SET deleted_at = NULL
    WHERE id = ANY($1::uuid[]) AND deleted_at IS NOT NULL AND owner_user_id = $2
    RETURNING id`;
  const rows = await queryMany(client, sql, [ids, ownerUserId]);
  return rows.length;
}

/**
 * m26090：列某用户**已软删**的题（题库管理页的「已删除」筛选）。
 *
 * 只列自己的题：公共题永远不会被软删（公共题不属于任何用户），
 * 所以这里不按 owner 分域查公共题，只查 owner_user_id = 该用户。
 */
export async function listDeleted(client, { ownerUserId, limit, offset } = {}) {
  const p = pageParams({ limit, offset });
  const where = ['deleted_at IS NOT NULL', 'owner_user_id = $1'];
  const params = [ownerUserId];
  return listRows(client, TABLE, where, params, {
    ...p,
    orderBy: 'deleted_at DESC, id DESC',
  });
}

/**
 * ★ m27163：按 source 统计**题型词表**（type -> count）。
 *
 * 语义：题型是**全局词表**（不是用户私有），所以不按 owner_user_id 过滤；
 * 但默认口径只统计 source='import' 的题（已导入题目里出现的题型）。
 *   * scope='imported'（默认）：source = 'import'
 *   * scope='other'          ：source <> 'import'
 *   * scope='all'            ：不限来源
 * 软删的题不计入（deleted_at IS NULL）。
 *
 * q：对 type 做 ILIKE 模糊匹配（转义 % / _，用本文件私有的 escapeLikePattern）。
 * 排序：count DESC, type ASC。
 *
 * @returns {Promise<Array<{type: string, count: number}>>}
 */
export async function listTypesBySource(client, { scope = 'imported', q = null, limit = 200 } = {}) {
  const where = ['deleted_at IS NULL'];
  const params = [];
  if (scope === 'imported') {
    where.push(`source = 'import'`);
  } else if (scope === 'other') {
    where.push(`source <> 'import'`);
  }
  if (q) {
    params.push(`%${escapeLikePattern(q)}%`);
    where.push(`type ILIKE $${params.length} ESCAPE '\\'`);
  }
  const capped = Math.min(Math.max(Number(limit) || 200, 1), 200);
  const sql = `SELECT type, COUNT(*)::int AS count
    FROM ${TABLE}
    WHERE ${where.join(' AND ')}
    GROUP BY type
    ORDER BY count DESC, type ASC
    LIMIT ${capped}`;
  const rows = await queryMany(client, sql, params);
  return rows.map((r) => ({ type: r.type, count: Number(r.count) }));
}

/**
 * ★ m27163：批量编辑标签（replace / add）。
 *
 * 只改**自己的**题：SQL 条件 owner_user_id = $2。
 * 公共题（owner_user_id IS NULL）与别人的题会被静默跳过（updated 少于 requested）。
 * 批量操作刻意**不带 version**（同 archiveBatch 的理由：题库是个人资产，冲突概率极低）。
 *
 * tags 以 jsonb 文本传入（用 toJsonbParam 序列化，遵守本仓库的 jsonb 列惯例）。
 *   * replace：tags 直接覆盖（空数组 → NULL = 清空标签）
 *   * add    ：与现有标签求并集（现有顺序在前，新标签追加，去重）
 *
 * @returns {Promise<number>} 实际更新的行数
 */
export async function updateTagsBatch(client, ids, tags, mode = 'replace', ownerUserId) {
  if (!Array.isArray(ids) || ids.length === 0) return 0;
  const list = Array.isArray(tags) ? tags : [];
  const tagsJsonb = list.length > 0 ? toJsonbParam(list) : null;
  const sql = `WITH target AS (
      SELECT q.id, q.tags AS old_tags
        FROM ${TABLE} q
       WHERE q.id = ANY($1::uuid[])
         AND q.deleted_at IS NULL
         AND q.owner_user_id = $2
    ), merged AS (
      SELECT t.id,
             t.old_tags,
             CASE
               WHEN $4::text = 'replace' THEN $3::jsonb
               ELSE (
                 SELECT COALESCE(jsonb_agg(s.t ORDER BY s.first_pos), '[]'::jsonb)
                   FROM (
                     SELECT u.t, MIN(u.pos) AS first_pos
                       FROM (
                         SELECT e.t, e.ord::int AS pos
                           FROM jsonb_array_elements_text(COALESCE(t.old_tags, '[]'::jsonb)) WITH ORDINALITY AS e(t, ord)
                         UNION ALL
                         SELECT n.t, 1000000 + n.ord::int
                           FROM jsonb_array_elements_text(COALESCE($3::jsonb, '[]'::jsonb)) WITH ORDINALITY AS n(t, ord)
                       ) u
                      GROUP BY u.t
                   ) s
               )
             END AS new_tags
        FROM target t
    )
    UPDATE ${TABLE} q
       SET tags = m.new_tags
      FROM merged m
     WHERE q.id = m.id
    RETURNING q.id`;
  const rows = await queryMany(client, sql, [ids, ownerUserId, tagsJsonb, mode]);
  return rows.length;
}

/**
 * 批量改归属（科目 / 考点）—— m30197 任务 C。
 *
 * 三条与任务书对齐的语义：
 *   1. 只改「自己的题」（`owner_user_id = $2`），公共题与别人的题静默跳过；
 *      subject_id / knowledge_node_id 是归属类字段，改公共题会污染别人的视图。
 *   2. `clearKnowledgeNode` 可以把考点置 NULL（「不指定考点」），但科目不能置空：
 *      知识点必须挂在科目下，脱离科目的题不会出现在任何考点树上。
 *   3. 只改科目、没显式给考点时，把考点一并置 NULL —— 旧考点属于旧科目，
 *      留着会得到「题在科目 A、考点却在科目 B 的子树里」这种自相矛盾的数据。
 *
 * 不带 version：批量操作与 updateTagsBatch 同口径（用户已在多选里确认过意图，
 * 逐行版本校验会让任意一行被别人改过就整批失败）。
 */
export async function updateAssignmentBatch(
  client,
  ids,
  { subjectId = null, knowledgeNodeId = null, clearKnowledgeNode = false } = {},
  ownerUserId,
) {
  if (!Array.isArray(ids) || ids.length === 0) return 0;

  const params = [ids, ownerUserId];
  const sets = [];

  if (subjectId) {
    params.push(subjectId);
    sets.push(`subject_id = $${params.length}::uuid`);
  }
  if (clearKnowledgeNode) {
    sets.push('knowledge_node_id = NULL');
  } else if (knowledgeNodeId) {
    params.push(knowledgeNodeId);
    sets.push(`knowledge_node_id = $${params.length}::uuid`);
  } else if (subjectId) {
    // 只换了科目：旧考点已经不属于新科目，必须清掉。
    sets.push('knowledge_node_id = NULL');
  }

  if (sets.length === 0) return 0;

  const sql = `UPDATE ${TABLE} q
                  SET ${sets.join(', ')},
                      updated_at = now()
                WHERE q.id = ANY($1::uuid[])
                  AND q.deleted_at IS NULL
                  AND q.owner_user_id = $2
                RETURNING q.id`;
  const rows = await queryMany(client, sql, params);
  return rows.length;
}

/**
 * 整批软删（m31124）：把某个批次下**自己的**题全部打上 tombstone。
 *
 * 为什么不用 archiveBatch 逐个 id：前端只知道 batch_id，不该先把整批题拉下来
 * 再回传一堆 id（题多时请求体会很大，而且中间还有并发漏网）。
 *
 * 条件三条：
 *   * `batch_id = $1` —— 只动这一批；
 *   * `owner_user_id = $2` —— 只动自己的（公共题、别人的题绝不可能被误伤）；
 *   * `deleted_at IS NULL` —— 已经是墓碑的跳过，返回值即「本次实际删掉几条」。
 *
 * 软删仍走 deleted_at（不物理删）：与单题删除、批量删除同一语义，
 * 题库管理页的「已删除」档还能看到并恢复。
 */
export async function archiveByBatch(client, batchId, ownerUserId) {
  if (!batchId || !ownerUserId) return 0;
  const sql = `UPDATE ${TABLE} SET deleted_at = now()
    WHERE batch_id = $1 AND deleted_at IS NULL AND owner_user_id = $2
    RETURNING id`;
  const rows = await queryMany(client, sql, [batchId, ownerUserId]);
  return rows.length;
}

/**
 * 数某个批次下的未删题数（m31124）。整批删除前的确认弹窗要靠它显示「将删除 N 道题」。
 * 过滤条件与 archiveByBatch 完全一致，否则会出现「说删 5 道实际删 3 道」。
 */
export async function countByBatch(client, batchId, ownerUserId) {
  if (!batchId || !ownerUserId) return 0;
  const sql = `SELECT count(*)::int AS n FROM ${TABLE}
    WHERE batch_id = $1 AND deleted_at IS NULL AND owner_user_id = $2`;
  const row = await queryOne(client, sql, [batchId, ownerUserId]);
  return row ? Number(row.n) || 0 : 0;
}
