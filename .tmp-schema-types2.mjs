import { readFileSync } from 'node:fs';
const env = {};
for (const line of readFileSync('.env','utf8').split(/\r?\n/)) { const m=/^([A-Z_]+)=(.*)$/.exec(line.trim()); if(m) env[m[1]]=m[2]; }
const conn = `postgresql://${env.PGUSER}:${encodeURIComponent(env.PGPASSWORD||'')}@${env.PGHOST}:5432/${env.PGDATABASE}?sslmode=require`;
async function sql(query, params=[]) {
  const r = await fetch(`https://${env.PGHOST}/sql`, { method:'POST', headers:{ 'Content-Type':'application/json','Neon-Connection-String':conn,'Neon-Raw-Text-Output':'false','Neon-Array-Mode':'false' }, body: JSON.stringify(params.length?{query,params}:{query}) });
  const t = await r.text();
  if (r.status !== 200) { const e = new Error(t); e.body = t; throw e; }
  return JSON.parse(t);
}
const cols = await sql(`SELECT column_name, data_type, udt_name, is_nullable, column_default FROM information_schema.columns WHERE table_schema='public' AND table_name='questions' ORDER BY ordinal_position`);
console.log('COLUMNS:'); for (const c of cols.rows) console.log(' ', c.column_name, '|', c.data_type, '|', c.udt_name, '| null:', c.is_nullable, '| def:', String(c.column_default||'').slice(0,30));
const ck = await sql(`SELECT conname, pg_get_constraintdef(oid) AS def FROM pg_constraint WHERE connamespace='public'::regnamespace AND contype='c' AND conrelid='public.questions'::regclass`);
console.log('CHECKS:'); for (const r of ck.rows) console.log(' ', r.conname, '=>', r.def);
const fk = await sql(`SELECT conname, pg_get_constraintdef(oid) AS def FROM pg_constraint WHERE connamespace='public'::regnamespace AND contype='f' AND conrelid='public.questions'::regclass`);
console.log('FKS:'); for (const r of fk.rows) console.log(' ', r.conname, '=>', r.def);
const en = await sql(`SELECT t.typname, string_agg(e.enumlabel, ',' ORDER BY e.enumsortorder) AS labels FROM pg_enum e JOIN pg_type t ON t.oid=e.enumtypid GROUP BY t.typname ORDER BY t.typname`);
console.log('ENUMS:'); for (const r of en.rows) console.log(' ', r.typname, '=', r.labels);
