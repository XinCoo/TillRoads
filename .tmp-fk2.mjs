import { neonSql } from './.tmp-neon-client.mjs';
const q = async (label, sql) => { try { const r = await neonSql(sql); console.log(label, JSON.stringify(r.rows, null, 1)); } catch(e){ console.log(label, 'ERR', e.message); } };
await q('FK', `SELECT conrelid::regclass AS tbl, conname, pg_get_constraintdef(oid) AS def FROM pg_constraint WHERE conrelid IN ('questions'::regclass,'import_batches'::regclass) AND contype='f'`);
await q('USERS', `SELECT id, nickname FROM users LIMIT 20`);
await q('TABLES', `SELECT table_name FROM information_schema.tables WHERE table_schema='public' ORDER BY 1`);
