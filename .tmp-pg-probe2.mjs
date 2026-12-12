process.loadEnvFile('.env');
console.log('PGSSLMODE=', JSON.stringify(process.env.PGSSLMODE), 'PGCONNECT_TIMEOUT=', process.env.PGCONNECT_TIMEOUT);
const { Client } = await import('pg');
for (const cfg of [
  { label: 'env-default', opts: {} },
  { label: 'ssl-require', opts: { ssl: { rejectUnauthorized: false } } },
]) {
  const c = new Client({ host: process.env.PGHOST, port: 5432, user: process.env.PGUSER, password: process.env.PGPASSWORD, database: process.env.PGDATABASE, connectionTimeoutMillis: 30000, ...cfg.opts });
  try { await c.connect(); const r = await c.query('SELECT 1 AS ok'); console.log(cfg.label, 'OK', JSON.stringify(r.rows)); }
  catch (e) { console.log(cfg.label, 'FAIL', e.code, e.message); }
  finally { await c.end().catch(() => {}); }
}
