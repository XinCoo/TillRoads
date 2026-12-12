import fs from 'node:fs/promises';
const base = 'https://tillroads-production.up.railway.app';
const token = process.env.TOK || 'tltest001';
const bytes = await fs.readFile('questions.json');
async function post(path, body) {
  const r = await fetch(base + path, {
    method: 'POST',
    headers: { 'Content-Type': 'application/json', Authorization: `Bearer ${token}` },
    body: JSON.stringify(body),
  });
  const text = await r.text();
  return { status: r.status, text: text.slice(0, 600) };
}
const baseBody = {
  filename: 'questions.json',
  mime: 'application/json',
  content_base64: bytes.toString('base64'),
  subject_mode: 'from_file',
  decisions: { duplicate_action: 'skip' },
};
console.log('preview:', JSON.stringify(await post('/questions/import/preview', baseBody)));
console.log('import plain:', JSON.stringify(await post('/questions/import', baseBody)));
console.log('import stale subject:', JSON.stringify(await post('/questions/import', { ...baseBody, subject_id: '33333333-3333-4333-8333-333333333399' })));
