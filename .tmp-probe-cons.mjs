import { neonSql } from "./.tmp-neon-client.mjs";
const cons = await neonSql(`SELECT con.conname, pg_get_constraintdef(con.oid) AS def
FROM pg_constraint con JOIN pg_class c ON c.oid=con.conrelid
WHERE c.relname='questions'`);
console.log("CONSTRAINTS:");
for (const r of cons.rows) console.log(" -", r.conname, "::", r.def);
const idx = await neonSql(`SELECT indexname, indexdef FROM pg_indexes WHERE tablename='questions'`);
console.log("INDEXES:");
for (const r of idx.rows) console.log(" -", r.indexdef);
const types = await neonSql(`SELECT DISTINCT type FROM questions ORDER BY 1`);
console.log("used types:", JSON.stringify(types.rows));
