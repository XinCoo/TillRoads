import { neonSql } from './.tmp-neon-client.mjs';
const q = async (label, sql, params=[]) => {
  try { const r = await neonSql(sql, params); console.log(label, JSON.stringify(r.rows)); }
  catch (e) { console.log(label, 'ERR', e.code, e.message); }
};
await q('cols', "SELECT column_name, data_type, is_nullable FROM information_schema.columns WHERE table_name='questions' ORDER BY ordinal_position");
await q('migrations', "SELECT name FROM migrations ORDER BY 1");
await q('batches', "SELECT id, user_id, filename, question_count, created_at FROM import_batches ORDER BY created_at DESC LIMIT 5");
await q('recentQ', "SELECT owner_user_id, count(*), max(created_at) FROM questions GROUP BY 1");
