import { neonSql } from './.tmp-neon-client.mjs';
// 清掉我刚才匿名复现写进去的 36 条 owner=NULL 的题（16:18:43–51Z）
const del = await neonSql(`DELETE FROM questions WHERE owner_user_id IS NULL AND created_at >= '2026-12-11 16:18:00+00' RETURNING id`);
console.log('deleted', del.rowCount);
const n = await neonSql(`SELECT count(*)::int AS n FROM questions`);
console.log('remaining', n.rows);
