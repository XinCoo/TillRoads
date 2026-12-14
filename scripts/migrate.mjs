// 执行 schema.sql 建库（本机无 psql 的替代方案）。
//
// 为什么需要这个脚本：
//   migrations/0001_init_up.sql 只有一行 `\ir ../schema.sql`，那是 psql 的元命令，
//   node-postgres 无法执行。而 schema.sql 本身是纯 SQL（零 psql 元命令），
//   且 server/ 的集成测试早就在用 client.query(SCHEMA_SQL) 一次性跑完整文件，
//   所以这里复用同一手法，无需安装 psql。
//
// 用法：
//   node scripts/migrate.mjs          # 建表（幂等，可重复执行）
//   node scripts/migrate.mjs --down   # 删表
//
// 环境变量从 .env 读取（PGHOST/PGPORT/PGUSER/PGPASSWORD/PGDATABASE/PGSSLMODE），
// pg 8.x 原生支持 PGSSLMODE，故 server/db/pool.mjs 无需任何改动。

import { readFile } from 'node:fs/promises';
import { dirname, join } from 'node:path';
import { fileURLToPath } from 'node:url';

const HERE = dirname(fileURLToPath(import.meta.url));
const ROOT = join(HERE, '..');

// Node >= 20.12 提供 process.loadEnvFile()；.env 不存在时静默跳过（CI 用 job env）。
try {
  process.loadEnvFile(join(ROOT, '.env'));
} catch {
  // .env 可选；缺失时依赖已导出的环境变量
}

const { createPool } = await import('../server/db/pool.mjs');

const down = process.argv.includes('--down');

// ★ m17431：schema 解冻后，schema.sql 不再是唯一事实来源。
//   这里按顺序执行「增量迁移文件」——它们都是纯 SQL 且幂等（IF NOT EXISTS / IF EXISTS），
//   可以重复执行。新增迁移时把文件加进对应数组即可，不要改 0001。
const UP_MIGRATIONS = [
  'migrations/0002_questions_owner.sql',
  'migrations/0003_practice.sql',
  'migrations/0004_question_mastery.sql',
  'migrations/0005_question_hidden.sql',
  'migrations/0006_exam_custom_defect_questions.sql',
  'migrations/0007_import_batch.sql',
  // ★ m40118：题库「官方题 / 私有题」标记（questions.is_official + idx_q_official）。
  'migrations/0008_question_official.sql',
  // ★ m53225：验证门禁（users.license_expires_at）+ 设备管理（user_devices，每账号最多 3 台）。
  //   只加列/加表，不改现有业务表。
  'migrations/0009_license_and_devices.sql',
];
// 回滚顺序与建表相反（先回 0003 再回 0002），否则外键依赖会挡住。
const DOWN_MIGRATIONS = [
  // ★ m53225：0009 的 down 排最前（逆序）：先删 user_devices 表与 users.license_expires_at 列。
  'migrations/0009_license_and_devices_down.sql',
  // ★ m40118：0008 的 down 必须排在最前（逆序执行）：它只加了一列一索引，
  //   回滚时也要先撤最晚的那个迁移，否则「新列还在但旧版本代码在跑」的窗口会更长。
  'migrations/0008_question_official_down.sql',
  'migrations/0007_import_batch_down.sql',
  'migrations/0006_exam_custom_defect_questions_down.sql',
  'migrations/0004_question_mastery_down.sql',
  'migrations/0003_practice_down.sql',
  'migrations/0002_questions_owner_down.sql',
];

const files = down
  ? [...DOWN_MIGRATIONS, 'migrations/0001_init_down.sql']
  : ['schema.sql', ...UP_MIGRATIONS];
const label = down ? 'DROP（清理）' : 'CREATE（建表）';

console.log(`[migrate] ${label} ← ${files.join(' , ')}`);
const statements = [];
for (const f of files) {
  const text = await readFile(join(ROOT, f), 'utf8');
  if (/^\s*\\/m.test(text)) {
    console.error(`[migrate] ${f} 含 psql 元命令（行首 \\）——本脚本只能执行纯 SQL 文件`);
    process.exit(1);
  }
  statements.push(text);
}
const sql = statements.join('\n');


const pool = createPool();
const started = Date.now();
let client;
try {
  // 先探活：Neon 免费层空闲会挂起实例，冷启动可能超过 pool 的 connectionTimeoutMillis
  await pool.query('SELECT 1 AS ok');
  console.log('[migrate] 连接成功，开始执行 DDL…');

  client = await pool.connect();
  await client.query(sql);
  console.log(`[migrate] 执行完成，用时 ${Date.now() - started} ms`);
} catch (err) {
  console.error(`[migrate] 失败：${err.code || ''} ${err.message}`);
  if (err.detail) console.error(`[migrate] detail: ${err.detail}`);
  if (err.hint) console.error(`[migrate] hint: ${err.hint}`);
  if (err.position) console.error(`[migrate] position: ${err.position}`);
  process.exitCode = 1;
} finally {
  if (client) client.release();
  await pool.end();
}
