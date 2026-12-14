// ============================================================================
// 题路 TillRoad · m53225 E：清空「用户业务数据」（保留账号与考试配置）
// ============================================================================
//
// ── 用法 ────────────────────────────────────────────────────────────────────
//   node scripts/clear-user-data.mjs                  # 自动尝试 loadEnvFile(.env)
//   node --env-file=.env scripts/clear-user-data.mjs  # 显式注入 .env（等价）
//   node scripts/clear-user-data.mjs --dry-run        # 只演练：统计「会删多少行」，最后 ROLLBACK
//
//   脚本**不会自动执行**。真正的 DELETE 之前必须人工在终端输入 YES。
//   非交互场景（stdin 不是 TTY / 读到 EOF）一律当作「取消」，绝不误删。
//
// ── ★★ 不可恢复 ★★ ─────────────────────────────────────────────────────────
//   本脚本执行的是**物理 DELETE**（不是把 deleted_at 置成 now() 的软删）：
//   删掉的行没有回收站、也没有 undo。对线上库（Neon）执行前请先备份：
//     * Neon 控制台 → Branches → Create branch（瞬间快照，最省事）；或
//     * pg_dump -Fc --no-owner "$PGDATABASE" -f tillroad-backup.dump
//   建议先跑一次 --dry-run 看统计，确认「删的行数」符合预期再真跑。
//
// ── 清理范围（DELETE；全部在同一个事务里，出错整体 ROLLBACK）─────────────────
//   assets                      私有题 / 作答 / 缺陷单的附件引用（官方题的附件保留）
//   practice_answers            练习作答明细
//   practice_sessions           练习记录头
//   question_mastery            掌握度标记（用户 × 题）
//   question_hidden             「这题我不想再看到」的隐藏记录
//   defect_questions            缺陷单 ↔ 题目关联（migrations/0006）
//   verifications               三次验证记录（V1/V2/V3）
//   actions                     缺陷单处理动作
//   defect_tickets              缺陷单本体
//   ai_generation_jobs          AI 生成任务（result_question_id 可能指向私有题）
//   attempts                    作答记录（含模考作答）
//   mock_exams                  模考
//   review_cycles               复盘周期（日/周/月）
//   plans                       计划
//   import_batches              题库导入批次账本（migrations/0007）
//   subjective_rubric_points    **仅私有题**的主观题评分要点（官方题的要点保留）
//   questions                   **仅私有题**：owner_user_id IS NOT NULL AND is_official IS NOT TRUE
//
// ── 保留范围（一行都不删）───────────────────────────────────────────────────
//   users                       账号（含 license_expires_at —— 许可有效期属于账号数据）
//   user_devices                已登记设备（每账号最多 3 台，属账号数据，不随业务数据清）
//   user_model_credentials      BYOK 密钥凭证（账号配置，不是学习业务数据）
//   exam_profiles               考试目标 / 配置
//   subjects                    科目
//   knowledge_nodes             考点树
//   capability_layers           能力层级模板（全站模板，无 user_id 归属）
//   questions（官方题）         owner_user_id IS NULL 或 is_official = TRUE 的题，及其全部附属数据
//
// ── 为什么必须是这个顺序（外键依赖；顺序错了会被 FK 直接挡住 23503）──────────
//   schema.sql / migrations 里指向 questions 的外键共 9 处，删 questions 之前必须
//   先把这些「引用行」清掉：
//     attempts.question_id                 → questions
//     defect_tickets.question_id           → questions
//     verifications.question_id            → questions
//     defect_questions.question_id         → questions
//     practice_answers.question_id         → questions
//     question_mastery.question_id         → questions
//     question_hidden.question_id          → questions
//     ai_generation_jobs.result_question_id → questions（schema.sql 文末 ALTER 补建）
//     subjective_rubric_points.question_id  → questions ON DELETE CASCADE
//   另有两条与 questions 无关但同样卡顺序：
//     attempts.mock_exam_id      → mock_exams  ⇒ attempts 必须先于 mock_exams
//     subjects.layer_template_id → capability_layers（只写在「保留」侧，不参与清理）
//
//   actions / verifications / defect_questions 的 defect_ticket_id 是 ON DELETE CASCADE，
//   理论上先生删 defect_tickets 也会被级联带走；这里仍显式先删，理由只有一条：
//   「每张表删了多少行」要能自检打印出来，而不是靠级联静默消失。
//   subjective_rubric_points 同理（CASCADE），也显式先删私有题的要点。
//
//   assets 没有外键（owner_type/owner_id 是多态引用），必须手工对齐，且**必须最先删**：
//   等 questions / attempts / defect_tickets 删完，就再也查不到它们的 id 了。
//   import_batches 与 questions.batch_id 之间**故意没有外键**（见 migrations/0007 注释：
//   「批次行是账本，题行是数据」），所以位置不受约束，放在 questions 之前只是为了
//   在输出里先看到账本行数。
//
// ── 两个口径说明（读脚本的人最容易在这里犯迷糊）────────────────────────────
//   1) 所有 DELETE **都不过滤 deleted_at**：
//      软删的私有题 / 缺陷单 / 练习记录同样是「用户产生的数据」；若跳过它们，
//      库里那堆 deleted_at 非空的垃圾永远清不掉。本脚本是「清空」，不是「清理未删的」。
//   2) 私有题判定写成 `owner_user_id IS NOT NULL AND is_official IS NOT TRUE`，
//      而不是只写 `owner_user_id IS NOT NULL`：migrations/0008 的注释预留了
//      「由管理员账号维护、owner 非空但 is_official = true」的场景。写成两个条件后，
//      真出现这种官方题也**不会**被误删；当前数据下两种写法等价（0008 的回填保证
//      owner 为空的才算官方题）。
//
// ── 取舍：不确定是否属于「用户业务数据」的表怎么处理的 ─────────────────────
//   * user_model_credentials：保留。它是用户的 BYOK 密钥（信封加密），属于**账号配置**，
//     和 license / 设备同一类；清学习数据不该顺手把人家密钥删了。
//   * user_devices：保留（任务书明确要求不动，设备管理另算）。
//   * capability_layers：保留。全站共享的能力层级模板，没有 user_id 归属。
//   * import_batches：清空。它是「用户导入了什么文件」的账本，属于用户产生的业务记录；
//     题被删之后留着批次行只会让前端下拉框里出现空批次。
//   * assets：只清「属于被删行」的那部分（私有题 / 作答 / 缺陷单）。
//     官方题的图片附件一行不动 —— 清了会让官方题库的题干图片变破图。
//     注意 assets 只存 storage_key 引用，删行不会删对象存储里的文件；
//     真实文件请按 storage_key 自行清理（脚本不碰外部存储，避免误删他人文件）。
//   * subjective_rubric_points：只清私有题的要点（官方主观题的要点必须留着）。
//
// ── 输出 ────────────────────────────────────────────────────────────────────
//   逐表打印删除行数 → 打印「保留表前后对比」→ 自检（被清表应为 0，保留表应不变）。
//   ★ 自检**在事务内、COMMIT 之前**做：不通过就 ROLLBACK，数据库一笔不差地恢复原样。
//     也就是说「官方题被误删 / 保留表漂移」这种事故永远不会真的落盘。
//   自检不通过时进程退出码为 1。
// ============================================================================

import { createInterface } from 'node:readline';
import { dirname, join } from 'node:path';
import { fileURLToPath, pathToFileURL } from 'node:url';

const HERE = dirname(fileURLToPath(import.meta.url));
const ROOT = join(HERE, '..');

// Node >= 20.12 提供 process.loadEnvFile()；.env 不存在时静默跳过。
try {
  process.loadEnvFile(join(ROOT, '.env'));
} catch {
  /* .env 可选：也允许用 --env-file=.env 在命令行注入 */
}

const REQUIRED_ENV = ['PGHOST', 'PGUSER', 'PGPASSWORD', 'PGDATABASE'];

/** 「私有题」的默认判定口径（当前 schema：questions 同时有 owner_user_id 与 is_official）。 */
export const PRIVATE_QUESTION_PREDICATE = 'owner_user_id IS NOT NULL AND is_official IS NOT TRUE';

/**
 * 构造清理步骤（顺序即执行顺序，理由见文件头「为什么必须是这个顺序」）。
 *
 * @param {string} qPred 「私有题」判定条件（SQL 片段，用于 questions 表）
 * @param {string} qOfficial 「官方题」判定条件（用于保留表自检）
 * 每步字段：
 *   key          — 输出/统计用的短名
 *   table        — 用于「老库缺表就跳过」的存在性检查
 *   requires     — 该 SQL 里还会读到的表；缺任何一张就跳过这一步
 *   sql          — 真正的 DELETE
 *   remainingSql — 自检：全部跑完后该表还剩几行（应为 0）
 *   note         — 打印用的人类可读说明
 */
function buildDeleteSteps(qPred, qOfficial) {
  return [
    {
      key: 'assets',
      table: 'assets',
      requires: ['questions', 'defect_tickets'],
      sql: `DELETE FROM assets a
             WHERE a.owner_type = 'attempt'
                OR a.owner_type = 'defect'
                OR (a.owner_type = 'question'
                    AND a.owner_id IN (SELECT q.id FROM questions q WHERE ${qPred}))`,
      // 全部清完后：任何 attempt/defect 附件、或指向已不存在题目的附件，都是残留。
      // 用 NOT EXISTS 而不是 NOT IN —— 子查询为空时 NOT IN 会把整表判成残留。
      remainingSql: `SELECT count(*)::int AS n FROM assets a
                      WHERE a.owner_type = 'attempt'
                         OR a.owner_type = 'defect'
                         OR (a.owner_type = 'question'
                             AND NOT EXISTS (SELECT 1 FROM questions q WHERE q.id = a.owner_id))`,
      note: '附件引用（官方题的附件保留）',
    },
    {
      key: 'practice_answers',
      table: 'practice_answers',
      requires: [],
      sql: 'DELETE FROM practice_answers',
      remainingSql: 'SELECT count(*)::int AS n FROM practice_answers',
      note: '练习作答明细',
    },
    {
      key: 'practice_sessions',
      table: 'practice_sessions',
      requires: [],
      sql: 'DELETE FROM practice_sessions',
      remainingSql: 'SELECT count(*)::int AS n FROM practice_sessions',
      note: '练习记录头',
    },
    {
      key: 'question_mastery',
      table: 'question_mastery',
      requires: [],
      sql: 'DELETE FROM question_mastery',
      remainingSql: 'SELECT count(*)::int AS n FROM question_mastery',
      note: '掌握度标记',
    },
    {
      key: 'question_hidden',
      table: 'question_hidden',
      requires: [],
      sql: 'DELETE FROM question_hidden',
      remainingSql: 'SELECT count(*)::int AS n FROM question_hidden',
      note: '题目隐藏记录',
    },
    {
      key: 'defect_questions',
      table: 'defect_questions',
      requires: [],
      sql: 'DELETE FROM defect_questions',
      remainingSql: 'SELECT count(*)::int AS n FROM defect_questions',
      note: '缺陷单↔题目关联',
    },
    {
      key: 'verifications',
      table: 'verifications',
      requires: [],
      sql: 'DELETE FROM verifications',
      remainingSql: 'SELECT count(*)::int AS n FROM verifications',
      note: '三次验证记录',
    },
    {
      key: 'actions',
      table: 'actions',
      requires: [],
      sql: 'DELETE FROM actions',
      remainingSql: 'SELECT count(*)::int AS n FROM actions',
      note: '缺陷单处理动作',
    },
    {
      key: 'defect_tickets',
      table: 'defect_tickets',
      requires: [],
      sql: 'DELETE FROM defect_tickets',
      remainingSql: 'SELECT count(*)::int AS n FROM defect_tickets',
      note: '缺陷单本体',
    },
    {
      key: 'ai_generation_jobs',
      table: 'ai_generation_jobs',
      requires: [],
      sql: 'DELETE FROM ai_generation_jobs',
      remainingSql: 'SELECT count(*)::int AS n FROM ai_generation_jobs',
      note: 'AI 生成任务',
    },
    {
      key: 'attempts',
      table: 'attempts',
      requires: [],
      sql: 'DELETE FROM attempts',
      remainingSql: 'SELECT count(*)::int AS n FROM attempts',
      note: '作答记录（含模考作答）',
    },
    {
      key: 'mock_exams',
      table: 'mock_exams',
      requires: [],
      sql: 'DELETE FROM mock_exams',
      remainingSql: 'SELECT count(*)::int AS n FROM mock_exams',
      note: '模考（attempts 已先删）',
    },
    {
      key: 'review_cycles',
      table: 'review_cycles',
      requires: [],
      sql: 'DELETE FROM review_cycles',
      remainingSql: 'SELECT count(*)::int AS n FROM review_cycles',
      note: '复盘周期',
    },
    {
      key: 'plans',
      table: 'plans',
      requires: [],
      sql: 'DELETE FROM plans',
      remainingSql: 'SELECT count(*)::int AS n FROM plans',
      note: '计划',
    },
    {
      key: 'import_batches',
      table: 'import_batches',
      requires: [],
      sql: 'DELETE FROM import_batches',
      remainingSql: 'SELECT count(*)::int AS n FROM import_batches',
      note: '导入批次账本',
    },
    {
      key: 'subjective_rubric_points',
      table: 'subjective_rubric_points',
      requires: ['questions'],
      sql: `DELETE FROM subjective_rubric_points
             WHERE question_id IN (SELECT q.id FROM questions q WHERE ${qPred})`,
      remainingSql: `SELECT count(*)::int AS n FROM subjective_rubric_points rp
                      WHERE NOT EXISTS (SELECT 1 FROM questions q WHERE q.id = rp.question_id)`,
      note: '私有主观题的评分要点（官方题的保留）',
    },
    {
      key: 'questions',
      table: 'questions',
      requires: [],
      sql: `DELETE FROM questions WHERE ${qPred}`,
      remainingSql: `SELECT count(*)::int AS n FROM questions WHERE ${qPred}`,
      note: '私有题（含已软删的）；官方题保留',
    },
  ];
}

/** 默认（当前 schema）的清理步骤，供外部检查/文档使用。 */
export const DELETE_STEPS = Object.freeze(
  buildDeleteSteps(PRIVATE_QUESTION_PREDICATE, 'owner_user_id IS NULL OR is_official IS TRUE'),
);

/**
 * 保留表：清理前后各数一次，必须完全相等。
 * 任一数字变化（例如官方题被误删）→ 自检不通过 → 退出码 1。
 */
function buildKeptChecks(qOfficial) {
  return [
    { key: 'users', label: '账号', sql: 'SELECT count(*)::int AS n FROM users' },
    { key: 'user_devices', label: '已登记设备', sql: 'SELECT count(*)::int AS n FROM user_devices' },
    {
      key: 'user_model_credentials',
      label: 'BYOK 凭证',
      sql: 'SELECT count(*)::int AS n FROM user_model_credentials',
    },
    { key: 'exam_profiles', label: '考试配置', sql: 'SELECT count(*)::int AS n FROM exam_profiles' },
    { key: 'subjects', label: '科目', sql: 'SELECT count(*)::int AS n FROM subjects' },
    { key: 'knowledge_nodes', label: '考点树', sql: 'SELECT count(*)::int AS n FROM knowledge_nodes' },
    {
      key: 'capability_layers',
      label: '能力层级模板',
      sql: 'SELECT count(*)::int AS n FROM capability_layers',
    },
    {
      key: 'questions_official',
      label: '官方题',
      sql: `SELECT count(*)::int AS n FROM questions WHERE ${qOfficial}`,
    },
  ];
}

export const KEPT_CHECKS = Object.freeze(
  buildKeptChecks('owner_user_id IS NULL OR is_official IS TRUE'),
);

// ---------------------------------------------------------------------------
// 小工具
// ---------------------------------------------------------------------------

/** 表是否存在（老库可能还没有 practice_* / import_batches 等增量表）。 */
async function tableExists(client, table) {
  const res = await client.query(
    `SELECT 1 AS ok FROM information_schema.tables
      WHERE table_schema = 'public' AND table_name = $1
      LIMIT 1`,
    [table],
  );
  return (res.rows?.length ?? 0) > 0;
}

/** 列是否存在（老库可能还没执行 migrations/0002 / 0008）。 */
async function columnExists(client, table, column) {
  const res = await client.query(
    `SELECT 1 AS ok FROM information_schema.columns
      WHERE table_schema = 'public' AND table_name = $1 AND column_name = $2
      LIMIT 1`,
    [table, column],
  );
  return (res.rows?.length ?? 0) > 0;
}

/** SELECT count(*)::int AS n 的取值。 */
async function countInt(client, sql) {
  const res = await client.query(sql);
  const row = res.rows?.[0] ?? {};
  return Number(row.n ?? 0);
}

/** DELETE 返回的受影响行数（pg 用 rowCount；兼容 PGlite 的 affectedRows）。 */
function affected(res) {
  return Number(res.rowCount ?? res.affectedRows ?? 0);
}

// ---------------------------------------------------------------------------
// 核心：清空逻辑（导出给演练/验证脚本复用；与 CLI 执行的是同一段 SQL）
// ---------------------------------------------------------------------------

/**
 * 在一个事务里清空用户业务数据（保留账号与考试配置）。
 *
 * @param {{query: Function}} client 具备 query(sql[, params]) 的客户端（pg PoolClient 或等价物）
 * @param {{dryRun?: boolean, log?: (msg: string) => void}} [options]
 *   dryRun = true 时全套 DELETE 照跑一遍（拿到真实行数），最后 ROLLBACK，不改动任何数据。
 * @returns {Promise<{
 *   ok: boolean, dryRun: boolean,
 *   steps: ReadonlyArray<object>, keptChecks: ReadonlyArray<object>,
 *   deleted: Record<string, number>, remaining: Record<string, number>,
 *   keptBefore: Record<string, number>, keptAfter: Record<string, number>,
 *   skipped: string[],
 * }>}
 */
export async function clearUserData(client, { dryRun = false, log = () => {} } = {}) {
  // 0) 老库兼容：按实际列是否存在决定「私有题」判定口径
  const hasOwner = await columnExists(client, 'questions', 'owner_user_id');
  const hasOfficial = await columnExists(client, 'questions', 'is_official');
  const qPred = !hasOwner
    ? null // 连归属列都没有 → 全库都是公共题，没有可清的私有题
    : hasOfficial
      ? PRIVATE_QUESTION_PREDICATE
      : 'owner_user_id IS NOT NULL';
  const qOfficial = !hasOwner
    ? 'TRUE'
    : hasOfficial
      ? 'owner_user_id IS NULL OR is_official IS TRUE'
      : 'owner_user_id IS NULL';

  const steps = buildDeleteSteps(qPred ?? 'FALSE', qOfficial);
  const keptChecks = buildKeptChecks(qOfficial);

  // 1) 存在性探测：缺表就跳过（而不是整脚本炸掉）
  const present = new Set();
  for (const step of steps) {
    const need = [step.table, ...step.requires];
    const found = [];
    for (const t of need) found.push(await tableExists(client, t));
    if (found.every(Boolean)) present.add(step.table);
  }
  const keptPresent = {};
  for (const check of keptChecks) {
    const t = check.key === 'questions_official' ? 'questions' : check.key;
    keptPresent[check.key] = await tableExists(client, t);
  }

  // 2) 保留表基线
  const keptBefore = {};
  for (const check of keptChecks) {
    keptBefore[check.key] = keptPresent[check.key] ? await countInt(client, check.sql) : 0;
  }

  const deleted = {};
  const remaining = {};
  const skipped = [];

  await client.query('BEGIN');
  try {
    for (const step of steps) {
      if (!present.has(step.table)) {
        skipped.push(step.table);
        log(`[clear-user-data] ${step.table.padEnd(26)} 跳过（表或依赖表不存在）`);
        continue;
      }
      const res = await client.query(step.sql);
      deleted[step.key] = affected(res);
      log(
        `[clear-user-data] ${step.table.padEnd(26)} -${String(deleted[step.key]).padStart(6)} 行  ${step.note}`,
      );
    }

    // 3) 自检：被清表应为 0，保留表应一行不少
    for (const step of steps) {
      if (skipped.includes(step.table)) continue;
      remaining[step.key] = await countInt(client, step.remainingSql);
    }
    const keptAfter = {};
    for (const check of keptChecks) {
      keptAfter[check.key] = keptPresent[check.key] ? await countInt(client, check.sql) : 0;
    }

    // 4) 先算结论，再决定 COMMIT / ROLLBACK。
    //    ★ 自检不通过必须**回滚**，不能抢 commit 再报错 ——
    //      一旦提交，删掉的行就真没了，事后报个错也救不回来。
    const residual = Object.entries(remaining).filter(([, n]) => n !== 0);
    const keptDrift = keptChecks.filter((c) => keptBefore[c.key] !== keptAfter[c.key]);
    const ok = residual.length === 0 && keptDrift.length === 0;

    if (residual.length > 0) {
      log(
        `[clear-user-data] ✗ 自检失败：清理后仍有残留 → ${residual
          .map(([k, n]) => `${k}=${n}`)
          .join(', ')}`,
      );
    }
    if (keptDrift.length > 0) {
      log(
        `[clear-user-data] ✗ 自检失败：保留表行数变化 → ${keptDrift
          .map((c) => `${c.key} ${keptBefore[c.key]}→${keptAfter[c.key]}`)
          .join(', ')}`,
      );
    }

    if (dryRun) {
      await client.query('ROLLBACK');
    } else if (ok) {
      await client.query('COMMIT');
    } else {
      await client.query('ROLLBACK');
      log('[clear-user-data] ✗ 自检未通过 → 已 ROLLBACK，数据库未发生任何改动。');
    }

    return { ok, dryRun, steps, keptChecks, deleted, remaining, keptBefore, keptAfter, skipped };
  } catch (err) {
    try {
      await client.query('ROLLBACK');
    } catch {
      /* ROLLBACK 失败不掩盖原始错误 */
    }
    throw err;
  }
}

/** 打印汇总（删除统计 / 保留对比 / 自检结论）。 */
export function printSummary(summary, log = console.log) {
  const { dryRun, steps, keptChecks, deleted, remaining, keptBefore, keptAfter, skipped } = summary;
  log('');
  log(`[clear-user-data] ——— 删除统计${dryRun ? '（DRY RUN：已回滚，实际未删）' : ''} ———`);
  for (const step of steps) {
    if (skipped.includes(step.table)) {
      log(`  ${step.table.padEnd(26)} ${'跳过'.padStart(8)}  ${step.note}`);
      continue;
    }
    const n = deleted[step.key] ?? 0;
    const left = remaining[step.key] ?? 0;
    log(`  ${step.table.padEnd(26)} ${String(-n).padStart(8)} 行  （残留 ${left}）  ${step.note}`);
  }
  const total = Object.values(deleted).reduce((a, b) => a + b, 0);
  log(`  ${'合计'.padEnd(26)} ${String(-total).padStart(8)} 行`);

  log('');
  log('[clear-user-data] ——— 保留数据（前后必须一致）———');
  for (const check of keptChecks) {
    const before = keptBefore[check.key] ?? 0;
    const after = keptAfter[check.key] ?? 0;
    const mark = before === after ? '=' : '≠ ★';
    log(
      `  ${check.key.padEnd(26)} ${String(before).padStart(8)} → ${String(after).padEnd(8)} ${mark}  ${check.label}`,
    );
  }
  log('');
  if (summary.ok) {
    log(
      `[clear-user-data] ✓ 自检通过：私有题与用户业务数据已清空（questions 残留 ${remaining.questions ?? 0}），账号与考试配置原样保留。`,
    );
  } else {
    log('[clear-user-data] ✗ 自检未通过，请立刻检查上面的残留/漂移行。');
  }
}

// ---------------------------------------------------------------------------
// CLI
// ---------------------------------------------------------------------------

const CONFIRM_PROMPT =
  '将清空所有用户的缺陷单、模考、复盘、私有题库，保留账号和考试配置。输入 YES 确认';

/**
 * 交互式确认：只有 trim 后严格等于 YES 才返回 true。
 * 非 TTY（管道/CI/重定向）或 EOF 一律返回 false —— 宁可取消，不可误删。
 *
 * input 参数只为可测试性注入（默认 process.stdin）；CLI 路径永远走默认值。
 * 这也意味着「YES 才继续」这条安全逻辑可以被自动化用例覆盖，
 * 而不是只能靠人工在终端里敲一遍。
 */
export function confirmByStdin(log = console.log, input = process.stdin) {
  return new Promise((resolve) => {
    if (!input.isTTY) {
      log('[clear-user-data] 当前 stdin 不是交互终端（TTY），为避免误删直接取消。');
      log('[clear-user-data] 请在真实终端里手动运行本脚本。');
      resolve(false);
      return;
    }
    const rl = createInterface({ input, output: process.stdout });
    let answered = false;
    rl.on('close', () => {
      // EOF / Ctrl-D / 被关闭：绝不当作确认
      if (!answered) {
        answered = true;
        log('[clear-user-data] 未收到确认输入（EOF），已取消。');
        resolve(false);
      }
    });
    rl.question(`${CONFIRM_PROMPT}：`, (answer) => {
      if (answered) return;
      answered = true;
      rl.close();
      const ok = String(answer ?? '').trim() === 'YES';
      log(
        ok
          ? '[clear-user-data] 已确认。'
          : `[clear-user-data] 输入不是 YES（收到 ${JSON.stringify(String(answer ?? ''))}），已取消。`,
      );
      resolve(ok);
    });
  });
}

async function main() {
  const dryRun = process.argv.includes('--dry-run') || process.argv.includes('--dryrun');

  const missing = REQUIRED_ENV.filter((k) => !process.env[k] || !process.env[k].trim());
  if (missing.length > 0) {
    console.error(`[clear-user-data] 缺少环境变量：${missing.join(', ')}`);
    console.error('[clear-user-data] 请先准备好 .env（或 --env-file=.env），其中至少包含：');
    console.error('[clear-user-data]   PGHOST=... / PGUSER=... / PGPASSWORD=... / PGDATABASE=...');
    console.error(
      '[clear-user-data]   （Neon 控制台 → Connection Details 可复制；PGSSLMODE=require 建议一并设置）',
    );
    process.exit(1);
  }

  console.log(`[clear-user-data] 目标库：${process.env.PGHOST} / ${process.env.PGDATABASE}`);
  console.log(
    '[clear-user-data] 操作：清空用户业务数据（缺陷单/模考/复盘/私有题库/练习/掌握度…），保留账号与考试配置。',
  );
  if (dryRun) {
    console.log('[clear-user-data] DRY RUN：只统计行数，事务最后回滚，不改动任何数据。');
  } else {
    console.log('[clear-user-data] ⚠ 物理删除，不可恢复。建议先 --dry-run 演练，并确认已有备份。');
    const confirmed = await confirmByStdin(console.log);
    if (!confirmed) {
      console.log('[clear-user-data] 已取消，未做任何改动。');
      return; // 取消 = exit code 0
    }
  }

  const { createPool } = await import('../server/db/pool.mjs');
  const pool = createPool();
  const client = await pool.connect();
  try {
    const summary = await clearUserData(client, { dryRun, log: console.log });
    printSummary(summary, console.log);
    if (!summary.ok) process.exitCode = 1;
  } catch (err) {
    console.error(`[clear-user-data] 失败：${err.code || ''} ${err.message}`);
    if (err.detail) console.error(`[clear-user-data] detail: ${err.detail}`);
    if (err.hint) console.error(`[clear-user-data] hint: ${err.hint}`);
    console.error('[clear-user-data] 事务已回滚，数据未被改动。');
    process.exitCode = 1;
  } finally {
    client.release();
    await pool.end();
  }
}

const IS_MAIN =
  process.argv[1] !== undefined && pathToFileURL(process.argv[1]).href === import.meta.url;
if (IS_MAIN) {
  await main();
}
