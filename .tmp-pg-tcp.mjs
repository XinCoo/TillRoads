process.loadEnvFile('.env');
const { Client } = await import('pg');
const c = new Client({ host: process.env.PGHOST, port: Number(process.env.PGPORT||5432), user: process.env.PGUSER, password: process.env.PGPASSWORD, database: process.env.PGDATABASE, ssl: { rejectUnauthorized: false }, connectionTimeoutMillis: 20000 });
try {
  await c.connect();
  const r = await c.query('SELECT count(*)::int n FROM users');
  console.log('PG_OK users=', r.rows[0].n);
} catch (e) { console.log('PG_ERR', e.code, '|', e.message); }
finally { try { await c.end(); } catch {} }
