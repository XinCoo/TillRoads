import { neonSql } from './.tmp-neon-client.mjs';
const q = await neonSql(`SELECT column_name AS c, data_type AS t, is_nullable AS n FROM information_schema.columns WHERE table_name='questions' ORDER BY ordinal_position`);
console.log(JSON.stringify(q.rows.slice(0,3)));
console.log(q.rows.map(r => `${r.c} ${r.t} ${r.n}`).join('\n'));
