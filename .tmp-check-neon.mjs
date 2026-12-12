import { neonSql } from './.tmp-neon-client.mjs';
const t = await neonSql("SELECT to_regclass('public.import_batches') AS ib, to_regclass('public.question_hidden') AS qh");
console.log('tables', t.rows);
const u = await neonSql("SELECT id, nickname, deleted_at FROM users ORDER BY created_at LIMIT 10");
console.log('users', u.rows);
