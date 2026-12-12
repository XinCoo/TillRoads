// 关键：默认值 + 唯一索引定义（500 常见来源：23502 not_null_violation / 42xxx）。
import { neonSql } from './.tmp-neon-client.mjs';
const q = async (sql) => { try { return (await neonSql(sql)).rows; } catch (e) { return [{ ERR: `${e.code}: ${e.message}` }]; } };
const show = async (t, sql) => { console.log(`\n--- ${t} ---`); console.table(await q(sql)); };

await show('questions 默认值', `SELECT column_name, column_default, is_nullable FROM information_schema.columns WHERE table_schema='public' AND table_name='questions' ORDER BY ordinal_position`);
await show('questions 索引定义', `SELECT indexname, indexdef FROM pg_indexes WHERE schemaname='public' AND tablename='questions'`);
await show('import_batches 索引定义', `SELECT indexname, indexdef FROM pg_indexes WHERE schemaname='public' AND tablename='import_batches'`);
await show('knowledge_nodes 默认值', `SELECT column_name, column_default, is_nullable FROM information_schema.columns WHERE table_schema='public' AND table_name='knowledge_nodes' ORDER BY ordinal_position`);
await show('knowledge_nodes 约束', `SELECT conname, pg_get_constraintdef(oid) AS def FROM pg_constraint WHERE conrelid='public.knowledge_nodes'::regclass`);
await show('题型/来源实际取值', `SELECT DISTINCT type, source FROM questions LIMIT 20`);
await show('questions 行数/owner 分布', `SELECT owner_user_id, count(*) FROM questions WHERE deleted_at IS NULL GROUP BY 1 ORDER BY 2 DESC LIMIT 10`);
await show('users 行数', `SELECT count(*) FROM users`);
