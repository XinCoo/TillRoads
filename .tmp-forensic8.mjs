import { neonSql } from './.tmp-neon-client.mjs';
const r = await neonSql(`SELECT column_name, data_type, is_nullable, column_default FROM information_schema.columns WHERE table_name='users' ORDER BY ordinal_position`);
console.log(JSON.stringify(r.rows,null,1));
const c = await neonSql(`SELECT count(*)::int AS n FROM users`);
console.log('users count', JSON.stringify(c.rows));
