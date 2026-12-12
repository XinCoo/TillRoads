import { neonSql } from './.tmp-neon-client.mjs';
const q = async (label, sql) => { try { const r = await neonSql(sql); console.log(label, JSON.stringify(r.rows)); } catch(e){ console.log(label,'ERR',e.code,e.message); } };
await q('enums', "SELECT t.typname, string_agg(e.enumlabel, ',' ORDER BY e.enumsortorder) labels FROM pg_type t JOIN pg_enum e ON e.enumtypid=t.oid GROUP BY 1 ORDER BY 1");
await q('batchFks', "SELECT conname, pg_get_constraintdef(oid) def FROM pg_constraint WHERE conrelid='import_batches'::regclass");
await q('batchCols', "SELECT column_name, data_type, is_nullable FROM information_schema.columns WHERE table_name='import_batches' ORDER BY ordinal_position");
