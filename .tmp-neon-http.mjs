// 通过 Neon HTTP(S) 驱动探测远程库 schema（本机 TCP 5432 被断，只能走 443）。
// 用法: node .tmp-neon-http.mjs "SELECT 1"
import { readFileSync } from 'node:fs';

const env = {};
for (const line of readFileSync('.env', 'utf8').split(/\r?\n/)) {
  const m = /^([A-Z_]+)=(.*)$/.exec(line.trim());
  if (m) env[m[1]] = m[2];
}
const host = env.PGHOST;
const conn = `postgresql://${env.PGUSER}:${encodeURIComponent(env.PGPASSWORD || '')}@${host}:5432/${env.PGDATABASE}?sslmode=require`;
const sql = process.argv[2] || 'SELECT 1 AS ok';

const res = await fetch(`https://${host}/sql`, {
  method: 'POST',
  headers: {
    'Content-Type': 'application/json',
    'Neon-Connection-String': conn,
    'Neon-Raw-Text-Output': 'true',
    'Neon-Array-Mode': 'false',
  },
  body: JSON.stringify({ query: sql, params: [] }),
});
console.log('status', res.status);
console.log(await res.text());
