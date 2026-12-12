// 找出 500 的确切失败 SQL：把每条语句的错误打出来。
import { readFile } from 'node:fs/promises';
import { neonSql } from './.tmp-neon-client.mjs';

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
        console.log(`\nFAIL #${n}: ${s.slice(0, 300)}`);
        console.log(`  params: ${JSON.stringify((params ?? []).map((p) => (p === null ? null : String(p).slice(0, 40))))}`);
        console.log(`  err: code=${e.code} constraint=${e.constraint} table=${e.table} detail=${e.detail}`);
        console.log(`  msg: ${e.message}`);
        throw e;
      }
    },
  };
}
const client = makeClient();
const { createApp } = await import('./server/index.mjs');
const pool = { connect: async () => client, query: client.query, end: async () => {} };
const app = createApp({ pool });
const server = app.listen(0, '127.0.0.1');
await new Promise((r) => server.once('listening', r));
const port = server.address().port;
const raw = await readFile('questions.json', 'utf8');
const body = JSON.stringify({
  filename: 'trace.json',
  mime: 'application/json',
  content_base64: Buffer.from(raw, 'utf8').toString('base64'),
  subject_mode: 'from_file',
});
const res = await fetch(`http://127.0.0.1:${port}/questions/import`, {
  method: 'POST',
  headers: { 'Content-Type': 'application/json', Authorization: 'Bearer tltest001' },
  body,
});
console.log(`\nSTATUS ${res.status} :: ${(await res.text()).slice(0, 300)}`);
await new Promise((r) => server.close(r));
process.exit(0);
