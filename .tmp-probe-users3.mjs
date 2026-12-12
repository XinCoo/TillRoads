// 核查：远程 Neon 的 users 表结构 + 客户端 token 映射出的 userId 是否真实存在。
import { neonSql } from './.tmp-neon-client.mjs';

const q = async (label, sql) => {
  console.log(`--- ${label} ---`);
  try {
    const r = await neonSql(sql);
    console.table(r.rows);
  } catch (e) {
    console.log(`ERROR ${e.code}: ${e.message}`);
  }
};

await q(
  'users 列',
  `SELECT column_name, data_type, is_nullable FROM information_schema.columns
   WHERE table_schema='public' AND table_name='users' ORDER BY ordinal_position`,
);

await q('users 全部行', `SELECT * FROM users ORDER BY id LIMIT 20`);

await q(
  '客户端 kDefaultUserId 是否存在',
  `SELECT id FROM users WHERE id='11111111-1111-4111-8111-111111111111'`,
);

await q(
  'questions 按 owner 计数（近 20 条）',
  `SELECT owner_user_id, count(*) AS n FROM questions GROUP BY owner_user_id ORDER BY n DESC`,
);

await q(
  'import_batches 现有行',
  `SELECT id, user_id, filename, question_count, created_at FROM import_batches ORDER BY created_at DESC LIMIT 10`,
);
