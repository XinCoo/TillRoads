import { readFileSync } from 'node:fs';
const env = {};
for (const line of readFileSync('.env','utf8').split(/\r?\n/)) { const m=/^([A-Z_]+)=(.*)$/.exec(line.trim()); if(m) env[m[1]]=m[2]; }
const host = env.PGHOST;
const conn = `postgresql://${env.PGUSER}:${encodeURIComponent(env.PGPASSWORD||'')}@${host}:5432/${env.PGDATABASE}?sslmode=require`;
async function q(sql){ const res = await fetch(`https://${host}/sql`,{method:'POST',headers:{'Content-Type':'application/json','Neon-Connection-String':conn,'Neon-Raw-Text-Output':'true'},body:JSON.stringify({query:sql,params:[]})}); const t=await res.text(); return `${res.status} ${t}`; }
console.log(await q("select column_name, data_type, is_nullable, column_default from information_schema.columns where table_name='questions' order by ordinal_position"));
