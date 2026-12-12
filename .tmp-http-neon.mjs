// 用 Neon HTTPS(每语句单发) + 显式事务 + SQL 追踪，跑真 HTTP 边界（含 auth/ownership/超时层）
import { readFile } from 'node:fs/promises';
import { neonSql } from './.tmp-neon-client.mjs';
import { createApp } from './server/index.mjs';

process.env.TOKENS = 'tltest001:11111111-1111-4111-8111-111111111111';
let stmt = 0;
function makeClient() {
  return {
    release() {},
    async query(sql, params = []) {
      const s = String(sql).replace(/\s+/g, ' ').trim();
      if (/^(BEGIN|COMMIT|ROLLBACK)$/i.test(s)) return { rows: [], rowCount: 0 };
      stmt += 1;
      const n = stmt;
      try {
        return await neonSql(s, params ?? []);
      } catch (e) {
        console.log(`FAIL #${n}: ${s.slice(0, 120)}`);
        console.log(`  params: ${JSON.stringify((params ?? []).map((p) => (p === null ? null : String(p).slice(0, 30))))}`);
        console.log(`  err: code=${e.code} constraint=${e.constraint} message=${e.message}`);
        throw e;
      }
    },
  };
}
const pool = { connect: async () => makeClient(), query: makeClient().query, end: async () => {} };
const app = createApp({ pool });
const server = app.listen(3012, '127.0.0.1');
await new Promise((r) => server.once('listening', r));

const raw = await readFile('questions.json', 'utf8');
const body = JSON.stringify({
  filename: 'questions.json', mime: 'application/json',
  content_base64: Buffer.from(raw, 'utf8').toString('base64'),
  subject_mode: 'from_file', decisions: { duplicate_action: 'skip' },
});
for (const p of ['/questions/import/preview', '/questions/import']) {
  stmt = 0;
  const t0 = Date.now();
  const res = await fetch(`http://127.0.0.1:3012${p}`, { method: 'POST', headers: { 'Content-Type': 'application/json', Authorization: 'Bearer tltest001' }, body });
  const text = await res.text();
  console.log(`${p} -> ${res.status} in ${Date.now() - t0}ms :: ${text.slice(0, 400)}`);
}
await new Promise((r) => server.close(r));
process.exit(0);
