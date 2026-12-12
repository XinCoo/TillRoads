// 假设 B 验证：部署的代码比库新（缺 0007 迁移）→ 42703 undefined_column / 42P01 undefined_table
//   → SQLSTATE → httpError 500 {error:'internal'}。检查远程库当前迁移落地情况。
import { neonSql } from './.tmp-neon-client.mjs';

const q = async (label, sql) => {
  try {
    const r = await neonSql(sql);
    console.log(`--- ${label} ---`);
    console.table(r.rows);
  } catch (e) {
    console.log(`--- ${label} --- ERROR ${e.code} ${e.message}`);
  }
};

await q(
  '迁移账本表是否存在',
  `SELECT table_name FROM information_schema.tables
   WHERE table_schema='public' AND table_name ILIKE '%migrat%'`,
);

await q(
  'questions 批次三列是否在',
  `SELECT column_name FROM information_schema.columns
   WHERE table_schema='public' AND table_name='questions'
     AND column_name IN ('batch_id','import_filename','imported_at')`,
);

await q(
  'import_batches 是否存在',
  `SELECT count(*) AS n FROM import_batches`,
);

await q(
  '题库总量 / 批次分布',
  `SELECT count(*) AS total,
          count(batch_id) AS with_batch,
          count(*) FILTER (WHERE owner_user_id IS NULL) AS public_rows
   FROM questions`,
);
