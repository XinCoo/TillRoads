import { neonSql } from "./.tmp-neon-client.mjs";
const cols = await neonSql(`SELECT column_name, data_type, is_nullable, column_default FROM information_schema.columns WHERE table_name='import_batches' ORDER BY ordinal_position`);
console.log("import_batches columns:", JSON.stringify(cols.rows, null, 1));
const cons = await neonSql(`SELECT con.conname, pg_get_constraintdef(con.oid) AS def FROM pg_constraint con JOIN pg_class c ON c.oid=con.conrelid WHERE c.relname='import_batches'`);
console.log("import_batches constraints:", JSON.stringify(cons.rows, null, 1));
const qh = await neonSql(`SELECT column_name, data_type FROM information_schema.columns WHERE table_name='question_hidden' ORDER BY ordinal_position`);
console.log("question_hidden columns:", JSON.stringify(qh.rows, null, 1));
