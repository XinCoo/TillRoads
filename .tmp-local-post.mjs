import fs from 'node:fs/promises';
const bytes = await fs.readFile('questions.json');
const body = {
  filename: 'questions.json',
  mime: 'application/json',
  content_base64: bytes.toString('base64'),
  subject_mode: 'from_file',
  decisions: { duplicate_action: 'skip' },
};
async function post(path, b) {
  const t0 = Date.now();
  const r = await fetch('http://127.0.0.1:3011' + path, {
    method: 'POST',
    headers: { 'Content-Type': 'application/json', Authorization: 'Bearer tltest001' },
    body: JSON.stringify(b),
  });
  const text = await r.text();
  return `${path} -> ${r.status} in ${Date.now() - t0}ms :: ${text.slice(0, 300)}`;
}
try {
  console.log(await post('/questions/import/preview', body));
} catch (e) { console.log('preview ERR', e.message); }
try {
  console.log(await post('/questions/import', body));
} catch (e) { console.log('import ERR', e.message); }
