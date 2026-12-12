import { neonSql } from "./.tmp-neon-client.mjs";
const r = await neonSql(`SELECT id, user_id, filename, question_count, created_at FROM import_batches ORDER BY created_at DESC LIMIT 8`);
console.log(JSON.stringify(r.rows, null, 1));
const q = await neonSql(`SELECT count(*)::int n FROM questions`);
console.log("questions total", JSON.stringify(q.rows));
const u = await neonSql(`SELECT id::text FROM users`);
const ids = u.rows.map(r=>r.id);
console.log("user ids", ids.join(" , "));
