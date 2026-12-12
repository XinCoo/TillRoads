import { readFile } from 'node:fs/promises';
const raw = await readFile('questions.json','utf8');
const doc = JSON.parse(raw);
const qs = doc.questions ?? doc;
const keys = new Set(); const diffs = new Set(); const types = new Set();
for (const q of qs) { Object.keys(q).forEach(k=>keys.add(k)); if (q.difficulty!==undefined) diffs.add(JSON.stringify(q.difficulty)); if (q.type) types.add(q.type); }
console.log('count', qs.length);
console.log('keys', [...keys].join(','));
console.log('difficulty values', [...diffs].join(' '));
console.log('types', [...types].join(' '));
