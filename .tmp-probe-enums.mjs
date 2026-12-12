import { readFileSync } from 'node:fs';
const env = {};
for (const line of readFileSync('.env','utf8').split(/\r?\n/)) { const m=/^([A-Z_]+)=(.*)$/.exec(line.trim()); if(m) env[m[1]]=m[2]; }
const host = env.PGHOST;
const conn = `postgresql://${env.PGUSER}:${encodeURIComponent(env.PGPASSWORD||'')}@${host}:5432/${env.PGDATABASE}?sslmode=require`;
async function q(sql){ const res = await fetch(`https://${host}/sql`,{method:'POST',headers:{'Content-Type':'application/json','Neon-Connection-String':conn,'Neon-Raw-Text-Output':'true'},body:JSON.stringify({query:sql,params:[]})}); const t=await res.text(); return {status:res.status, t}; }
for (const s of [
 "select t.typname, string_agg(e.enumlabel, ',' order by e.enumsortorder) vals from pg_type t join pg_enum e on e.enumtypid=t.oid group by t.typname order by t.typname",
 "select conname, pg_get_constraintdef(oid) from pg_constraint where conrelid='questions'::regclass",
 "select tgname from pg_trigger where tgrelid='questions'::regclass" ]) {
  const r = await q(s); console.log(r.status, r.t.slice(0,1600), "\n");
}
