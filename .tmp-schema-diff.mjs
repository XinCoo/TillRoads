// 对比远程 Neon 实际 schema 与仓库 migrations 的差异（500 的真正来源往往在这里）。
import { neonSql } from './.tmp-neon-client.mjs';

const q = async (sql) => {
  try { return (await neonSql(sql)).rows; } catch (e) { return [{ ERR: `${e.code}: ${e.message}` }]; }
};
const show = async (title, sql) => { console.log(`\n--- ${title} ---`); console.table(await q(sql)); };

await show('users 列', `SELECT column_name, data_type, is_nullable, column_default FROM information_schema.columns WHERE table_schema='public' AND table_name='users' ORDER BY ordinal_position`);
await show('question_hidden 列', `SELECT column_name, data_type FROM information_schema.columns WHERE table_schema='public' AND table_name='question_hidden' ORDER BY ordinal_position`);
await show('question_hidden 约束', `SELECT conname, pg_get_constraintdef(oid) AS def FROM pg_constraint WHERE conrelid='public.question_hidden'::regclass`);
await show('import_batches 列', `SELECT column_name, data_type, is_nullable FROM information_schema.columns WHERE table_schema='public' AND table_name='import_batches' ORDER BY ordinal_position`);
await show('import_batches 约束', `SELECT conname, pg_get_constraintdef(oid) AS def FROM pg_constraint WHERE conrelid='public.import_batches'::regclass`);
await show('questions 约束', `SELECT conname, pg_get_constraintdef(oid) AS def FROM pg_constraint WHERE conrelid='public.questions'::regclass`);
await show('enum 类型', `SELECT t.typname, string_agg(e.enumlabel, ',' ORDER BY e.enumsortorder) AS labels FROM pg_type t JOIN pg_enum e ON e.enumtypid=t.oid GROUP BY t.typname ORDER BY t.typname`);
await show('knowledge_nodes 列', `SELECT column_name, data_type, is_nullable FROM information_schema.columns WHERE table_schema='public' AND table_name='knowledge_nodes' ORDER BY ordinal_position`);
await show('subjects 列', `SELECT column_name, data_type, is_nullable FROM information_schema.columns WHERE table_schema='public' AND table_name='subjects' ORDER BY ordinal_position`);
await show('迁移记录表?', `SELECT table_name FROM information_schema.tables WHERE table_schema='public' AND table_name LIKE '%migrat%'`);
