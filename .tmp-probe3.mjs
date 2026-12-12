import { neonSql } from './.tmp-neon-client.mjs';
const r = async (sql, p=[]) => (await neonSql(sql, p)).rows;
console.log("all users:", JSON.stringify(await r("SELECT id, nickname, deleted_at FROM users ORDER BY created_at")));
console.log("owner of questions:", JSON.stringify(await r("SELECT owner_user_id, count(*)::int n FROM questions GROUP BY 1 ORDER BY 2 DESC LIMIT 10")));
console.log("batches:", JSON.stringify(await r("SELECT id, user_id, filename, question_count, created_at FROM import_batches ORDER BY created_at DESC LIMIT 5")));
