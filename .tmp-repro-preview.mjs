// 专测预检端点：POST /questions/import/preview（不写库）。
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
      console.log(`  >> FAIL #${stmt}: ${s.slice(0, 220)}`);
      console.log(`     code=${e.code} constraint=${e.constraint} table=${e.table} column=${e.column} detail=${e.detail}`);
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
const tag = Date.now().toString(36);

function q(i, label, extra = {}) {
  return {
    type: 'choice',
    stem: `【预检${tag}-${label}-${i}】题干`,
    options: [{ key: 'A', text: '甲' }, { key: 'B', text: '乙' }],
    answer: 'A',
    analysis: '解析',
    ...extra,
  };
}

const bodies = [
  ['裸数组', JSON.stringify([q(1, 'bare'), q(2, 'bare')]), 'application/json', {}],
  ['对象包 questions', JSON.stringify({ questions: [q(1, 'obj')] }), 'application/json', {}],
  ['from_file 新科目', JSON.stringify({ questions: [q(1, 'nf', { subject: '预检新科目' })] }), 'application/json', { subject_mode: 'from_file' }],
  ['uniform 合法科目', JSON.stringify({ questions: [q(1, 'uni')] }), 'application/json', { subject_mode: 'uniform', subject_id: 'da768673-0f93-4f6d-8da4-867c13cc09e3' }],
  ['带 decisions', JSON.stringify({ questions: [q(1, 'dec')], decisions: { duplicate_action: 'skip' } }), 'application/json', {}],
  ['tillroad 文件', JSON.stringify({ format: 'tillroad', version: 1, subjects: [], knowledge_nodes: [], questions: [q(1, 'tr')] }), 'application/json', {}],
];

for (const [name, content, mime, extra] of bodies) {
  stmt = 0;
  try {
    const res = await fetch(`http://127.0.0.1:${port}/questions/import/preview`, {
      method: 'POST',
      headers: { 'Content-Type': 'application/json', Authorization: 'Bearer tltest001' },
      body: JSON.stringify({ filename: `预检-${tag}.json`, mime, content_base64: Buffer.from(content, 'utf8').toString('base64'), ...extra }),
    });
    const text = await res.text();
    console.log(`\n### preview ${name} -> ${res.status} :: ${text.slice(0, 300)}`);
  } catch (e) {
    console.log(`\n### preview ${name} -> THROW ${e.message}`);
  }
}

await new Promise((r) => server.close(r));
process.exit(0);
