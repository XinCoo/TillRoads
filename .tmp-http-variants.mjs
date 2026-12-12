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
      try { return await neonSql(s, params ?? []); }
      catch (e) {
        console.log(`  FAIL#${stmt}: ${s.slice(0, 140)}`);
        console.log(`    params: ${JSON.stringify((params ?? []).map((p) => (p === null ? null : String(p).slice(0, 28))))}`);
        console.log(`    err: code=${e.code} constraint=${e.constraint} msg=${e.message}`);
        throw e;
      }
    },
  };
}
const pool = { connect: async () => makeClient(), query: makeClient().query, end: async () => {} };
const app = createApp({ pool });
const server = app.listen(3013, '127.0.0.1');
await new Promise((r) => server.once('listening', r));

const raw = await readFile('questions.json', 'utf8');
const b64 = Buffer.from(raw, 'utf8').toString('base64');
async function run(label, extra, filename) {
  stmt = 0;
  const body = JSON.stringify({ filename, mime: 'application/json', content_base64: b64, ...extra });
  const t0 = Date.now();
  try {
    const res = await fetch(`http://127.0.0.1:3013/questions/import`, { method: 'POST', headers: { 'Content-Type': 'application/json', Authorization: 'Bearer tltest001' }, body });
    const text = await res.text();
    console.log(`[${label}] -> ${res.status} in ${Date.now()-t0}ms :: ${text.slice(0, 220)}`);
  } catch (e) { console.log(`[${label}] FETCH ERR ${e.message}`); }
}

await run('A skip 再次导入同文件', { subject_mode: 'from_file', decisions: { duplicate_action: 'skip' } }, 'questions.json');
await run('B overwrite 覆盖重复题', { subject_mode: 'from_file', decisions: { duplicate_action: 'overwrite' } }, 'questions.json');
await run('C uniform 无科目', { subject_mode: 'uniform' }, 'uni.json');
await run('D from_file + 选的科目', { subject_mode: 'from_file', subject_id: '33333333-3333-4333-8333-333333333331', decisions: { duplicate_action: 'skip' } }, 'withsubject.json');

// 清理
for (const f of ['questions.json','uni.json','withsubject.json']) {
  await neonSql('DELETE FROM questions WHERE import_filename=$1', [f]);
  await neonSql('DELETE FROM import_batches WHERE filename=$1', [f]);
}
console.log('cleanup done');
await new Promise((r) => server.close(r));
process.exit(0);
