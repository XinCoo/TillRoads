// 用 Neon HTTPS 客户端 + 真 HTTP 边界，跑一组「可疑请求体」找 500 的输入条件。
import { readFile } from 'node:fs/promises';
import { neonSql } from './.tmp-neon-client.mjs';
import { createApp } from './server/index.mjs';

process.env.TOKENS = 'tltest001:11111111-1111-4111-8111-111111111111';
function makeClient() {
  return {
    release() {},
    async query(sql, params = []) {
      const s = String(sql).replace(/\s+/g, ' ').trim();
      if (/^(BEGIN|COMMIT|ROLLBACK)$/i.test(s)) return { rows: [], rowCount: 0 };
      return neonSql(s, params ?? []);
    },
  };
}
const pool = { connect: async () => makeClient(), query: makeClient().query, end: async () => {} };
const app = createApp({ pool });
const server = app.listen(0, '127.0.0.1');
await new Promise((r) => server.once('listening', r));
const port = server.address().port;
const raw = await readFile('questions.json', 'utf8');
const b64 = Buffer.from(raw, 'utf8').toString('base64');

const cases = [
  ['baseline from_file', { subject_mode: 'from_file' }],
  ['no subject_mode', {}],
  ['stale subject_id', { subject_mode: 'from_file', subject_id: '33333333-3333-4333-8333-333333333399' }],
  ['real subject_id (其他用户科目)', { subject_mode: 'uniform', subject_id: 'da768673-0f93-4f6d-8da4-867c13cc09e3' }],
  ['subject + node 同科目', { subject_mode: 'uniform', subject_id: '33333333-3333-4333-8333-333333333331', knowledge_node_id: '44444444-4444-4444-8444-444444444401' }],
  ['node 跨科目', { subject_mode: 'uniform', subject_id: '33333333-3333-4333-8333-333333333332', knowledge_node_id: '44444444-4444-4444-8444-444444444401' }],
  ['stale node', { subject_mode: 'uniform', subject_id: '33333333-3333-4333-8333-333333333331', knowledge_node_id: '44444444-4444-4444-8444-4444444444ff' }],
  ['non-uuid subject', { subject_mode: 'uniform', subject_id: 'custom-reasons' }],
  ['default_type bogus', { subject_mode: 'from_file', default_type: 'not_a_type' }],
  ['decisions overwrite', { subject_mode: 'from_file', decisions: { duplicate_action: 'overwrite' } }],
];

for (const [name, extra] of cases) {
  const body = JSON.stringify({ filename: 'questions.json', mime: 'application/json', content_base64: b64, ...extra });
  const res = await fetch(`http://127.0.0.1:${port}/questions/import`, {
    method: 'POST',
    headers: { 'Content-Type': 'application/json', Authorization: 'Bearer tltest001' },
    body,
  });
  const text = await res.text();
  console.log(`\n### ${name} -> ${res.status}\n${text.slice(0, 240)}`);
}
await new Promise((r) => server.close(r));
process.exit(0);
