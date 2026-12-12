import { readFile } from 'node:fs/promises';
import { neonSql } from './.tmp-neon-client.mjs';
const OWNER = '11111111-1111-4111-8111-111111111111';
const { runImport } = await import('./server/routes/questions_import.mjs');
const { httpError } = await import('./server/routes/_http.mjs');
const raw = JSON.parse(await readFile('questions.json','utf8'));
// 只取 2 道题，把 difficulty 改成中文
const arr = Array.isArray(raw) ? raw : raw.questions;
const two = arr.slice(0,2).map(q => ({ ...q, difficulty: '中等' }));
const payload = Array.isArray(raw) ? two : { ...raw, questions: two };
const body = { filename: 'probe-cn-difficulty.json', mime: 'application/json',
  content_base64: Buffer.from(JSON.stringify(payload),'utf8').toString('base64'),
  subject_mode: 'from_file', default_type: 'choice', source: 'import' };
const client = { release(){}, async query(sql, params=[]) {
  const s = String(sql).replace(/\s+/g,' ').trim();
  if (/^(BEGIN|COMMIT|ROLLBACK)$/i.test(s)) return { rows: [], rowCount: 0 };
  return neonSql(s, params ?? []);
}};
const pool = { connect: async () => client, query: client.query };
try {
  const r = await runImport(pool, body, OWNER);
  console.log('OK new=', r.imported.new);
} catch (e) {
  console.log('THROWN code=', e.code, 'msg=', e.message);
  console.log('httpError ->', JSON.stringify(httpError(e)));
}
try { const d = await neonSql("DELETE FROM questions WHERE import_filename=$1 RETURNING id", ['probe-cn-difficulty.json']); console.log('cleanup', d.rowCount); } catch(e){ console.log('cleanup fail', e.message); }
try { await neonSql("DELETE FROM import_batches WHERE filename=$1", ['probe-cn-difficulty.json']); } catch(e){}
