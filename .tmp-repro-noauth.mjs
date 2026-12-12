// 假设 A 验证：生产未配置 TOKENS（鉴权关闭）→ ownerUserId = null
//   → import_batches.user_id NOT NULL 违例（23502）→ 被 httpError 吞成 500 {error:'internal'}
// 这与用户看到的「后端返回 500」完全吻合，且本地带 TOKENS 的复现永远看不到。
import { readFileSync } from 'node:fs';
import { neonSql } from './.tmp-neon-client.mjs';

// ★ 关键：不设 TOKENS
let stmt = 0;
const client = {
  release() {},
  async query(sql, params = []) {
    const s = String(sql).replace(/\s+/g, ' ').trim();
    stmt += 1;
    try {
      return await neonSql(s, params ?? []);
    } catch (e) {
      console.log(`  >> FAIL #${stmt}: ${s.slice(0, 200)}`);
      console.log(`     code=${e.code} constraint=${e.constraint} detail=${e.detail}`);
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
const arr = JSON.parse(raw.toString('utf8'));
const tag = Date.now().toString(36);
const fresh = arr.map((q) => ({ ...q, stem: `【无鉴权${tag}】${q.stem}` }));

stmt = 0;
const res = await fetch(`http://127.0.0.1:${port}/questions/import`, {
  method: 'POST',
  headers: { 'Content-Type': 'application/json' },
  body: JSON.stringify({
    filename: `noauth-${tag}.json`,
    mime: 'application/json',
    content_base64: Buffer.from(JSON.stringify(fresh), 'utf8').toString('base64'),
  }),
});
console.log(`\n### 无鉴权导入 -> ${res.status}`);
console.log((await res.text()).slice(0, 500));

await new Promise((r) => server.close(r));
process.exit(0);
