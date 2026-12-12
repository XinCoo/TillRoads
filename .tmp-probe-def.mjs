import { neonSql } from "./.tmp-neon-client.mjs";
for (const t of ["knowledge_nodes","subjects","questions","import_batches"]) {
  const r = await neonSql(`SELECT column_name, column_default, is_nullable FROM information_schema.columns WHERE table_name=$1 ORDER BY ordinal_position`, [t]);
  console.log("==", t);
  for (const row of r.rows) console.log("  ", row.column_name, "|", row.column_default, "|", row.is_nullable);
}
