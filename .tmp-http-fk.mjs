import { readFile } from 'node:fs/promises';
import { neonSql } from './.tmp-neon-client.mjs';
import { createApp } from './server/index.mjs';

process.env.TOKENS = 'tltest001:11111111-1111-4111-8111-111111111111';
function makeClient() {
  return { release() {}, async query(sql, params = []) {
    const s = String(sql).replace(/\s+/g, ' ').trim();
    if (/^(BEGIN|COMMIT|ROLLBACK)$/i.test(s)) return { rows: [], rowCount: 0 };
    try { return await neonSql(s, params ?? []); } catch (e) { console.log(`  SQLErr code=${e.code} constraint=${e.constraint} msg=${String(e.message).slice(0,140)}`); throw e; }
  }};
}
const pool = { connect: async () => makeClient(), query: makeClient().query, end: async () => {} };
const app = createApp({ pool });
const server = app.listen(3014, '127.0.0.1');
await new Promise((r) => server.once('listening', r));
const raw = await readFile('questions.json', 'utf8');
const b64 = Buffer.from(raw, 'utf8').toString('base64');
async function run(label, extra) {
  const body = JSON.stringify({ filename: 'q-'+label+'.json', mime: 'application/json', content_base64: b64, ...extra });
  const res = await fetch('http://127.0.0.1:3014/questions/import', { method: 'POST', headers: { 'Content-Type': 'application/json', Authorization: 'Bearer tltest001' }, body });
  const text = await res.text();
  console.log(`[${label}] -> ${res.status} :: ${text.slice(0, 200)}`);
}
await run('bogus-subject', { subject_mode: 'uniform', subject_id: '99999999-9999-4999-8999-999999999999' });
await run('bogus-node', { subject_mode: 'uniform', subject_id: '33333333-3333-4333-8333-333333333331', knowledge_node_id: '99999999-9999-4999-8999-999999999998' });
await run('bad-source', { subject_mode: 'uniform', source: 'ai' });
await new Promise((r) => server.close(r));
for (const f of ['q-bogus-subject.json','q-bogus-node.json','q-bad-source.json']) {
  await neonSql('DELETE FROM questions WHERE import_filename=$1',[f]);
  await neonSql('DELETE FROM import_batches WHERE filename=$1',[f]);
}
console.log('cleanup done');
process.exit(0);
