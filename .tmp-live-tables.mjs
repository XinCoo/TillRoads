import { neonSql } from './.tmp-neon-client.mjs';
const t = await neonSql("SELECT table_name FROM information_schema.tables WHERE table_schema='public' ORDER BY table_name");
console.log(t.rows.map(r=>r.table_name).join(', '));
const m = await neonSql("SELECT column_name FROM information_schema.columns WHERE table_name='questions' ORDER BY ordinal_position");
console.log('questions:', m.rows.map(r=>r.column_name).join(', '));
