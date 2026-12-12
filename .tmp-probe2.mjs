import { neonSql } from './.tmp-neon-client.mjs';
const s = await neonSql(`SELECT id, exam_profile_id, name, kind FROM subjects WHERE deleted_at IS NULL ORDER BY created_at`);
console.log('SUBJECTS:', JSON.stringify(s.rows));
const k = await neonSql(`SELECT column_name AS c, data_type AS t, is_nullable AS n, column_default AS d FROM information_schema.columns WHERE table_name='knowledge_nodes' ORDER BY ordinal_position`);
console.log(k.rows.map(r => `${r.c} ${r.t} null=${r.n} default=${r.d}`).join('\n'));
const n = await neonSql(`SELECT id, subject_id, title FROM knowledge_nodes WHERE deleted_at IS NULL LIMIT 10`);
console.log('NODES:', JSON.stringify(n.rows));
