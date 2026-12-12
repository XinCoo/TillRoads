process.loadEnvFile('.env');
const { createPool } = await import('./server/db/pool.mjs');
const pool = createPool({ connectionTimeoutMillis: 45000, max: 2 });
pool.on('error', (e) => console.log('poolErr', e.code, e.message));
try {
  const c = await pool.connect();
  console.log('connected');
  const r = await c.query('SELECT count(*)::int n FROM questions');
  console.log('count', r.rows);
  c.release();
} catch (e) {
  console.log('CONNECT/QUERY FAIL:', e.code, '|', e.message);
  console.log(Object.keys(e));
}
await pool.end().catch(()=>{});
