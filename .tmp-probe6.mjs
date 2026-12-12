import { neonSql } from './.tmp-neon-client.mjs';
const r = async (sql) => (await neonSql(sql, [])).rows;
console.log("users cols:", JSON.stringify(await r("SELECT column_name, data_type, is_nullable, column_default FROM information_schema.columns WHERE table_name='users' ORDER BY ordinal_position")));
console.log("users rows:", JSON.stringify(await r("SELECT id, nickname, created_at FROM users ORDER BY created_at")));
console.log("batches:", JSON.stringify(await r("SELECT count(*) FROM import_batches")));
console.log("recent questions by owner:", JSON.stringify(await r("SELECT owner_user_id, count(*) FROM questions WHERE deleted_at IS NULL GROUP BY 1")));
