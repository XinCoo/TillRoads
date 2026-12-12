import { neonSql } from './.tmp-neon-client.mjs';
const fks = await neonSql(`SELECT conrelid::regclass AS tbl, conname, pg_get_constraintdef(oid) AS def FROM pg_constraint WHERE contype='f' AND confrelid='users'::regclass ORDER BY 1`);
console.log(fks.rows);
