import { createNeonPool } from './.tmp-neon-client.mjs';
import { runImport } from './server/routes/questions_import.mjs';
import { httpError } from './server/routes/_http.mjs';
import fs from 'node:fs';
const buf = fs.readFileSync('questions.json');
const body = { filename: 'questions.json', mime: 'application/json', content_base64: buf.toString('base64'), subject_mode: 'from_file' };
const pool = createNeonPool();
for (const owner of ['deadbeef-dead-4ead-8ead-deadbeefdead']) {
  try {
    const r = await runImport(pool, body, owner);
    console.log('OK owner=', owner, JSON.stringify(r).slice(0,120));
  } catch (e) {
    console.log('ERR owner=', owner, 'code=', e.code, 'msg=', e.message);
    console.log('  -> httpError:', JSON.stringify(httpError(e)));
  }
}
