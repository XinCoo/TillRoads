import { neonSql } from "./.tmp-neon-client.mjs";
const cols = await neonSql(`select table_name, column_name, data_type, is_nullable from information_schema.columns where table_schema='public' and table_name in ('questions','import_batches','question_batches') order by table_name, ordinal_position`);
for (const r of cols.rows ?? cols) console.log([r.table_name, r.column_name, r.data_type, r.is_nullable].join(" | "));
console.log("---- tables ----");
const t = await neonSql(`select table_name from information_schema.tables where table_schema='public' order by 1`);
console.log((t.rows ?? t).map(r=>r.table_name).join(", "));
process.exit(0);
