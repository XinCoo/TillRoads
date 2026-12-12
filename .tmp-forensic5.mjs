import { neonSql } from './.tmp-neon-client.mjs';
const q = async (label, sql) => { try { const r = await neonSql(sql); console.log(label, JSON.stringify(r.rows, null, 1)); } catch(e){ console.log(label,'ERR',e.code,e.message); } };
await q('users', "SELECT id, nickname, created_at FROM users ORDER BY created_at");
await q('batchesAll', "SELECT id, user_id, filename, question_count, created_at FROM import_batches ORDER BY created_at DESC");
