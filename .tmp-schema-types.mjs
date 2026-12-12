import { readFileSync } from 'node:fs';
const env = {};
for (const line of readFileSync('.env','utf8').split(/\r?\n/)) { const m=/^([A-Z_]+)=(.*)$/.exec(line.trim()); if(m) env[m[1]]=m[2]; }
const conn = `postgresql://${env.PGUSER}:${encodeURIComponent(env.PGPASSWORD||'')}@${env.PGHOST}:5432/${env.PGDATABASE}?sslmode=require`;
async function sql(query, params=[]) {
  const r = await fetch(`https://${env.PGHOST}/sql`, { method:'POST', headers:{ 'Content-Type':'application/json','Neon-Connection-String':conn,'Neon-Raw-Text-Output':'true','Neon-Array-Mode':'false' }, body: JSON.stringify(params.length?{query,params}:{query}) });
  const t = await r.text();
  if (r.status !== 200) throw new Error(t);
  return JSON.parse(t);
}
const cols = await sql(`SELECT table_name, column_name, data_type, udt_name, is_nullable, column_default FROM information_schema.columns WHERE table_schema='public' AND table_name IN ('questions','knowledge_nodes','import_batches') ORDER BY table_name, ordinal_position`);
for (const c of cols.rows) console.log(c[0], c[1], c[2], c[3], c[4], (c[5]||'').slice(0,40));
console.log('--- enums ---');
const en = await sql(`SELECT t.typname, e.enumlabel FROM pg_enum e JOIN pg_type t ON t.oid=e.enumtypid ORDER BY t.typname, e.enumsortorder`);
for (const r of en.rows) console.log(r[0], r[1]);
console.log('--- checks ---');
const ck = await sql(`SELECT conrelid::regclass::text, conname, pg_get_constraintdef(oid) FROM pg_constraint WHERE connamespace='public'::regnamespace AND contype='c' AND conrelid::regclass::text IN ('questions','knowledge_nodes','import_batches')`);
for (const r of ck.rows) console.log(r[0], r[1], r[2]);
