import { createNeonPool, neonSql } from './.tmp-neon-client.mjs';
import { runImport } from './server/routes/questions_import.mjs';
import { httpError } from './server/routes/_http.mjs';
import fs from 'node:fs';
const owner = '11111111-1111-4111-8111-111111111111';
const subs = await neonSql(`SELECT id, name, owner_user_id FROM subjects WHERE owner_user_id = $1`, [owner]);
console.log('subjects of demo user:', subs.rows);
const buf = fs.readFileSync('questions.json');
for (const sub of (subs.rows.length ? subs.rows : [null])) {
  const body = { filename: 'questions.json', mime: 'application/json', content_base64: buf.toString('base64'), subject_mode: 'from_file' };
  if (sub) body.subject_id = sub.id;
  try {
    const r = await runImport(createNeonPool(), body, owner);
    console.log('OK subject=', sub?.name, 'new=', r.imported.new, 'batch=', r.batch_id);
  } catch (e) {
    console.log('ERR subject=', sub?.name, 'code=', e.code, 'msg=', e.message, '-> ', JSON.stringify(httpError(e)));
  }
}
