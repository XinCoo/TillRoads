import { readFileSync } from 'node:fs';
const env = {};
for (const line of readFileSync('.env','utf8').split(/\r?\n/)) { const m=/^([A-Z_]+)=(.*)$/.exec(line.trim()); if(m) env[m[1]]=m[2]; }
const host = env.PGHOST;
const conn = `postgresql://${env.PGUSER}:${encodeURIComponent(env.PGPASSWORD||'')}@${host}:5432/${env.PGDATABASE}?sslmode=require`;
async function q(sql){ const res = await fetch(`https://${host}/sql`,{method:'POST',headers:{'Content-Type':'application/json','Neon-Connection-String':conn,'Neon-Raw-Text-Output':'true'},body:JSON.stringify({query:sql,params:[]})}); const t=await res.text(); return {status:res.status, t}; }
for (const s of [
 "select id, nickname, created_at from users order by created_at",
 "select count(*) as q from questions",
 "select id, filename, question_count, created_at from import_batches order by created_at desc limit 10",
 "select count(*) as s from subjects" ]) {
  const r = await q(s); console.log(r.status, r.t.slice(0,1800), "\n");
}
