// 核查远程 Neon 上「导入会踩到」的枚举值 / 唯一索引 / 约束。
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
  'question_source 枚举值',
  `SELECT e.enumlabel, e.enumsortorder FROM pg_enum e JOIN pg_type t ON t.oid=e.enumtypid WHERE t.typname='question_source' ORDER BY e.enumsortorder`,
);

await q(
  'questions.difficulty 枚举值',
  `SELECT t.typname, e.enumlabel FROM pg_enum e JOIN pg_type t ON t.oid=e.enumtypid WHERE t.typname IN ('question_difficulty','difficulty_level') ORDER BY t.typname, e.enumsortorder`,
);

await q(
  'idx_q_hash 是否唯一',
  `SELECT indexname, indexdef FROM pg_indexes WHERE schemaname='public' AND indexname='idx_q_hash'`,
);

await q(
  'questions 约束',
  `SELECT conname, pg_get_constraintdef(oid) AS def FROM pg_constraint WHERE conrelid='public.questions'::regclass ORDER BY conname`,
);

await q(
  'import_batches 约束与列',
  `SELECT column_name, data_type, is_nullable, column_default FROM information_schema.columns WHERE table_schema='public' AND table_name='import_batches' ORDER BY ordinal_position`,
);

await q(
  'users 全部（看 token 对应）',
  `SELECT id, username FROM users ORDER BY created_at LIMIT 20`,
);
