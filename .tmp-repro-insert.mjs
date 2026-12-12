// 关键复现：用**全新内容**（不重复）的题去打导入，才能真正走到 INSERT。
// 上一版矩阵里 36 道题库里已存在 → 全部跳过 → 根本没跑 INSERT，所以全是 200。
import { neonSql } from './.tmp-neon-client.mjs';

process.env.TOKENS = 'tltest001:11111111-1111-4111-8111-111111111111';
let stmt = 0;
const client = {
  release() {},
  async query(sql, params = []) {
    const s = String(sql).replace(/\s+/g, ' ').trim();
    if (/^(BEGIN|COMMIT|ROLLBACK)$/i.test(s)) return { rows: [], rowCount: 0 };
    stmt += 1;
    const n = stmt;
    try {
      return await neonSql(s, params ?? []);
    } catch (e) {
      console.log(`  >> FAIL #${n}: ${s.slice(0, 240)}`);
      console.log(`     code=${e.code} constraint=${e.constraint} table=${e.table} detail=${e.detail}`);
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

// 全新题（含 stem 唯一标记，保证哈希不重复）
function payload(extra = {}, label = '') {
  const questions = [1, 2, 3].map((i) => ({
    type: 'choice',
    stem: `【复现${tag}-${label}-${i}】以下哪项正确？`,
    options: [
      { key: 'A', text: '选项甲' },
      { key: 'B', text: '选项乙' },
    ],
    answer: 'A',
    analysis: '因为甲。',
  }));
  return JSON.stringify({ questions, ...extra });
}

const cases = [
  ['无 subject_id（未分类）', { subject_mode: 'from_file' }],
  ['合法 subject_id', { subject_mode: 'uniform', subject_id: 'da768673-0f93-4f6d-8da4-867c13cc09e3' }],
  ['不存在但合法 uuid 的 subject', { subject_mode: 'uniform', subject_id: '99999999-9999-4999-8999-999999999999' }],
  ['非 uuid 的 subject', { subject_mode: 'uniform', subject_id: 'custom-reasons' }],
  ['合法 subject + 别人科目的 node', { subject_mode: 'uniform', subject_id: 'da768673-0f93-4f6d-8da4-867c13cc09e3', knowledge_node_id: '44444444-4444-4444-8444-444444444401' }],
  ['不存在 node', { subject_mode: 'uniform', subject_id: 'da768673-0f93-4f6d-8da4-867c13cc09e3', knowledge_node_id: '77777777-7777-4777-8777-777777777777' }],
];

for (const [name, extra] of cases) {
  stmt = 0;
  const res = await fetch(`http://127.0.0.1:${port}/questions/import`, {
    method: 'POST',
    headers: { 'Content-Type': 'application/json', Authorization: 'Bearer tltest001' },
    body: JSON.stringify({ filename: `probe-${tag}.json`, mime: 'application/json', content_base64: Buffer.from(payload(extra, name), 'utf8').toString('base64') }),
  });
  const text = await res.text();
  console.log(`\n### ${name} -> ${res.status} :: ${text.slice(0, 200)}`);
}
await new Promise((r) => server.close(r));
process.exit(0);
