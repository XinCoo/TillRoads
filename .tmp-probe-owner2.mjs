import { neonSql } from './.tmp-neon-client.mjs';
const cols = await neonSql(`SELECT column_name, data_type FROM information_schema.columns WHERE table_name='subjects' ORDER BY ordinal_position`);
console.log('subjects cols:', cols.rows.map(r=>r.column_name).join(','));
const q = await neonSql(`SELECT owner_user_id, count(*)::int AS n, max(created_at) AS latest FROM questions GROUP BY 1 ORDER BY n DESC`);
console.log('questions by owner:', q.rows);
const d = await neonSql(`SELECT user_id, count(*)::int AS n FROM defect_tickets GROUP BY 1`);
console.log('defects by user:', d.rows);
const ib = await neonSql(`SELECT count(*)::int FROM import_batches`);
console.log('batches:', ib.rows);
