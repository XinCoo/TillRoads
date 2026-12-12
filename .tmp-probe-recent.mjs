import { neonSql } from './.tmp-neon-client.mjs';
const r = await neonSql(`SELECT date_trunc('hour', created_at) AS h, owner_user_id, count(*)::int AS n, min(import_filename) AS f
  FROM questions WHERE created_at > '2026-12-01' GROUP BY 1,2 ORDER BY 1 DESC`);
console.log(r.rows);
