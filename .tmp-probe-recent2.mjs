import { neonSql } from './.tmp-neon-client.mjs';
const r = await neonSql(`SELECT to_char(created_at,'HH24:MI:SS.MS') AS t, owner_user_id, import_filename, batch_id, count(*)::int AS n
  FROM questions WHERE created_at > '2026-12-11 15:30:00+00' GROUP BY 1,2,3,4 ORDER BY 1 DESC`);
console.log(r.rows);
