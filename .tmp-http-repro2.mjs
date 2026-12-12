import { readFile } from 'node:fs/promises';
process.loadEnvFile('.env');
process.env.TOKENS = process.env.TOKENS || 'tltest001:11111111-1111-4111-8111-111111111111';
const { createPool } = await import('./server/db/pool.mjs');
const pool = createPool({ connectionTimeoutMillis: 45000, max: 4 });
pool.on('error', (e) => console.log('poolsiderr', e.code, e.message));

// 记录每条 SQL 与其错误，定位 ECONNRESET 发生在哪一步
const origConnect = pool.connect.bind(pool);
let stmtNo = 0;
pool.connect = async () => {
  const c = await origConnect();
  const q = c.query.bind(c);
  c.query = async (sql, params) => {
    stmtNo += 1;
    const n = stmtNo;
    try { return await q(sql, params); }
    catch (e) {
      console.log(`FAILED stmt #${n}:`, String(sql).replace(/\s+/g,' ').slice(0,140));
      console.log('  err:', e.code, '|', e.message, '|', e.syscall || '', e.errno || '');
      throw e;
    }
  };
  return c;
};

const { createApp } = await import('./server/index.mjs');
const app = createApp({ pool });
const server = app.listen(0, '127.0.0.1');
await new Promise((r) => server.once('listening', r));
const port = server.address().port;
const raw = await readFile('questions.json', 'utf8');
const body = JSON.stringify({ filename: 'questions.json', mime: 'application/json',
  content_base64: Buffer.from(raw, 'utf8').toString('base64'),
  subject_mode: 'from_file', default_type: 'choice', source: 'import' });

for (const i of [1,2,3]) {
  stmtNo = 0;
  const t0 = Date.now();
  const res = await fetch(`http://127.0.0.1:${port}/questions/import`, {
    method: 'POST',
    headers: { 'Content-Type': 'application/json', Authorization: 'Bearer tltest001' },
    body,
  });
  const text = await res.text();
  console.log(`try${i}: STATUS ${res.status} in ${Date.now()-t0}ms body=${text.slice(0,300)}`);
}
await new Promise((r) => server.close(r));
await pool.end();
