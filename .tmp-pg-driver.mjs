// 用真实 pg 驱动（TCP + pooler + SSL）连 Neon —— 这才和线上同一条路径。
// 之前用 neon HTTP driver 测过，那是另一种客户端，测不出 pg 特有的失败。
import { readFileSync } from 'node:fs';
import pg from 'pg';

const env = {};
for (const line of readFileSync('.env', 'utf8').split(/\r?\n/)) {
  const m = line.match(/^([A-Z_][A-Z0-9_]*)=(.*)$/);
  if (m) env[m[1]] = m[2].replace(/^["']|["']$/g, '');
}
console.log('PGHOST =', env.PGHOST);

const pool = new pg.Pool({
  host: env.PGHOST,
  port: Number(env.PGPORT || 5432),
  user: env.PGUSER,
  password: env.PGPASSWORD,
  database: env.PGDATABASE,
  ssl: { rejectUnauthorized: false },
  max: 10,
  idleTimeoutMillis: 5000,
  connectionTimeoutMillis: 5000,
});

const t0 = Date.now();
try {
  const r = await pool.query('SELECT 1 AS ok, current_setting($1) AS ss, version() AS v', ['statement_timeout']);
  console.log(`连接成功 ${Date.now() - t0}ms`, r.rows[0].ok, r.rows[0].v.slice(0, 40));
  console.log('statement_timeout =', r.rows[0].ss);
  const r2 = await pool.query(`SHOW statement_timeout`);
  console.log('SHOW statement_timeout =', r2.rows[0].statement_timeout);
  const r3 = await pool.query(`SELECT to_regclass('public.questions') IS NOT NULL AS has_q, count(*)::int AS n FROM questions`);
  console.log(r3.rows[0]);
} catch (e) {
  console.log(`连接/查询失败 ${Date.now() - t0}ms:`, e.code, e.message);
} finally {
  await pool.end();
}
