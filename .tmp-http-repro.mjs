// 走真实 HTTP + 真实 pg 池 + 真实 Neon，复现「点导入 → 500」。
import { readFile } from 'node:fs/promises';
process.loadEnvFile('.env');
process.env.TOKENS = process.env.TOKENS || 'tltest001:11111111-1111-4111-8111-111111111111';
const { createPool } = await import('./server/db/pool.mjs');
const pool = createPool({ connectionTimeoutMillis: 45000, max: 4 });
pool.on('error', () => {});
const { createApp } = await import('./server/index.mjs');
const app = createApp({ pool });
const server = app.listen(0, '127.0.0.1');
await new Promise((r) => server.once('listening', r));
const port = server.address().port;
const raw = await readFile('questions.json', 'utf8');
const body = { filename: 'questions.json', mime: 'application/json',
  content_base64: Buffer.from(raw, 'utf8').toString('base64'),
  subject_mode: 'from_file', default_type: 'choice', source: 'import' };
const t0 = Date.now();
const res = await fetch(`http://127.0.0.1:${port}/questions/import`, {
  method: 'POST',
  headers: { 'Content-Type': 'application/json', Authorization: 'Bearer tltest001' },
  body: JSON.stringify(body),
});
const text = await res.text();
console.log('STATUS', res.status, 'in', Date.now() - t0, 'ms');
console.log('BODY', text.slice(0, 800));
await new Promise((r) => server.close(r));
await pool.end();
