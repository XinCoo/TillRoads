import { neonSql } from './.tmp-neon-client.mjs';
const r = async (sql, p=[]) => (await neonSql(sql, p)).rows;
console.log("columns:", JSON.stringify(await r("SELECT column_name, data_type, udt_name, is_nullable FROM information_schema.columns WHERE table_name='questions' ORDER BY ordinal_position")));
// 机制验证：用不存在的 user_id 插 import_batches
try {
  await neonSql("INSERT INTO import_batches (user_id, filename, question_count) VALUES ($1,$2,0)", ['00000000-0000-4000-8000-0000000000ff','probe-500.json']);
  console.log("insert unknown user: OK (unexpected)");
} catch (e) {
  console.log("insert unknown user FAILED:", e.code, e.constraint, (e.message||'').slice(0,120));
}
