// 用工作区里真实的 questions.json（36 题裸数组）打导入，逼近用户真实操作。
import { readFileSync } from 'node:fs';
import { neonSql } from './.tmp-neon-client.mjs';

process.env.TOKENS = 'tltest001:11111111-1111-4111-8111-111111111111';
let stmt = 0;
const client = {
  release() {},
  async query(sql, params = []) {
    const s = String(sql).replace(/\s+/g, ' ').trim();
    stmt += 1;
    try {
      return await neonSql(s, params ?? []);
    } catch (e) {
      console.log(`  >> FAIL #${stmt}: ${s.slice(0, 260)}`);
      console.log(`     code=${e.code} detail=${e.detail} constraint=${e.constraint}`);
      throw e;
    }
  },
};
const { createApp } = await import('./server/index.mjs');
const pool = { connect: async () => client, query: client.query, end: async () => {} };
const app = createApp({ pool });
const server = app.listen(0, '127.0.0.1');
await new Promise((r) => server.once('listening', r));
const port = server.address().port;

const raw = readFileSync('questions.json');
const tag = Date.now().toString(36);

// 真实文件原样导入
stmt = 0;
let res = await fetch(`http://127.0.0.1:${port}/questions/import`, {
  method: 'POST',
  headers: { 'Content-Type': 'application/json', Authorization: 'Bearer tltest001' },
  body: JSON.stringify({ filename: 'questions.json', mime: 'application/json', content_base64: raw.toString('base64') }),
});
console.log(`\n### 真实 questions.json 原样 -> ${res.status}`);
console.log((await res.text()).slice(0, 400));

// 把它改写题干后再次导入（模拟"改一版再导"）
const arr = JSON.parse(raw.toString('utf8'));
const mutated = arr.map((q) => ({ ...q, stem: `【改版${tag}】${q.stem}` }));
stmt = 0;
res = await fetch(`http://127.0.0.1:${port}/questions/import`, {
  method: 'POST',
  headers: { 'Content-Type': 'application/json', Authorization: 'Bearer tltest001' },
  body: JSON.stringify({ filename: 'questions-v2.json', mime: 'application/json', content_base64: Buffer.from(JSON.stringify(mutated), 'utf8').toString('base64'), subject_mode: 'from_file' }),
});
console.log(`\n### 改版 36 题 + from_file -> ${res.status}`);
console.log((await res.text()).slice(0, 400));

await new Promise((r) => server.close(r));
process.exit(0);
