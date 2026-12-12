import { readFileSync } from 'node:fs';
import { neonSql } from './.tmp-neon-client.mjs';

const u = await neonSql(`SELECT id, nickname, created_at FROM users ORDER BY created_at`);
console.log('users:', u.rows?.length);
for (const r of u.rows ?? []) console.log('  ', r.id, JSON.stringify(r.nickname), r.created_at);

const q = await neonSql(
  `SELECT owner_user_id, count(*)::int AS n FROM questions WHERE deleted_at IS NULL GROUP BY owner_user_id`,
);
console.log('questions by owner:');
for (const r of q.rows ?? []) console.log('  ', r.owner_user_id, r.n);

const b = await neonSql(`SELECT user_id, count(*)::int AS n FROM import_batches GROUP BY user_id`);
console.log('batches by user:');
for (const r of b.rows ?? []) console.log('  ', r.user_id, r.n);

const fks = await neonSql(
  `SELECT conname, conrelid::regclass::text AS tbl FROM pg_constraint WHERE contype='f' AND conrelid::regclass::text IN ('questions','import_batches') ORDER BY 1`,
);
console.log('fks:', (fks.rows ?? []).map((r) => `${r.tbl}.${r.conname}`).join(', '));

const readme = readFileSync('README.md', 'utf8');
const idx = readme.indexOf('分发前检查清单');
console.log('--- README token table excerpt ---');
console.log(readme.slice(idx, idx + 1600));
process.exit(0);
