import { neonSql } from './.tmp-neon-client.mjs';
const r = async (sql, p=[]) => (await neonSql(sql, p)).rows;
for (const [label, sql] of [
  ['defect_tickets by user', "SELECT user_id, count(*)::int n FROM defect_tickets GROUP BY 1 ORDER BY 2 DESC"],
  ['exam_profiles by user', "SELECT user_id, count(*)::int n FROM exam_profiles GROUP BY 1 ORDER BY 2 DESC"],
  ['subjects by user', "SELECT user_id, count(*)::int n FROM subjects GROUP BY 1 ORDER BY 2 DESC"],
  ['latest questions', "SELECT id, owner_user_id, source, batch_id, import_filename, created_at FROM questions ORDER BY created_at DESC LIMIT 5"],
  ['latest profiles', "SELECT id, user_id, name, created_at FROM exam_profiles ORDER BY created_at DESC LIMIT 5"],
]) {
  try { console.log(label, '=>', JSON.stringify(await r(sql))); } catch (e) { console.log(label, 'ERR', e.code, e.message); }
}
