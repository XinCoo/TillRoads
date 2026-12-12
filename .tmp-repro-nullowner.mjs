import { createNeonPool } from './.tmp-neon-client.mjs';
import { runImport } from './server/routes/questions_import.mjs';
import fs from 'node:fs';
const buf = fs.readFileSync('questions.json');
const body = { filename: 'questions.json', mime: 'application/json', content_base64: buf.toString('base64'), subject_mode: 'from_file' };
const pool = createNeonPool();
try {
  const r = await runImport(pool, body, null);   // ★ 无鉴权：ownerUserId = null
  console.log('OK', JSON.stringify(r).slice(0,300));
} catch (e) {
  console.log('ERR code=', e.code, 'statusCode=', e.statusCode, 'msg=', e.message);
  console.log('detail=', e.detail, 'constraint=', e.constraint);
}
