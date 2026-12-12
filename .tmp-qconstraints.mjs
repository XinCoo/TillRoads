import { neonSql } from './.tmp-neon-client.mjs';
const q = async (label, sql) => { try { const r = await neonSql(sql); console.log(label, JSON.stringify(r.rows, null, 1)); } catch(e){ console.log(label, 'ERR', e.message); } };
await q('COLS', `SELECT column_name, data_type, udt_name, is_nullable, column_default FROM information_schema.columns WHERE table_name='questions' ORDER BY ordinal_position`);
await q('CHECKS', `SELECT conname, pg_get_constraintdef(oid) AS def FROM pg_constraint WHERE conrelid='questions'::regclass AND contype='c'`);
await q('TRIGGERS', `SELECT tgname, pg_get_triggerdef(oid) AS def FROM pg_trigger WHERE tgrelid='questions'::regclass AND NOT tgisinternal`);
await q('ENUMS', `SELECT t.typname, string_agg(e.enumlabel, ',' ORDER BY e.enumsortorder) AS labels FROM pg_type t JOIN pg_enum e ON e.enumtypid=t.oid GROUP BY 1 ORDER BY 1`);
