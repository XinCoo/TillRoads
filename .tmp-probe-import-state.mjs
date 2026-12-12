import { neonSql } from './.tmp-neon-client.mjs';

const owner = '11111111-1111-4111-8111-111111111111';

const eps = await neonSql(
  `SELECT id, name, deleted_at FROM exam_profiles WHERE user_id = $1 ORDER BY name`,
  [owner],
);
console.log('exam_profiles:', eps.rows?.length);
for (const r of eps.rows ?? []) console.log('  ', r.id, JSON.stringify(r.name), r.deleted_at ? 'DELETED' : '');

const subj = await neonSql(
  `SELECT s.id, s.name, s.deleted_at FROM subjects s JOIN exam_profiles ep ON ep.id = s.exam_profile_id WHERE ep.user_id = $1 AND ep.deleted_at IS NULL ORDER BY s.name`,
  [owner],
);
console.log('subjects:', subj.rows?.length);
for (const r of subj.rows ?? []) console.log('  ', r.id, JSON.stringify(r.name), r.deleted_at ? 'DELETED' : '');

const nodes = await neonSql(
  `SELECT kn.id, kn.title, kn.deleted_at FROM knowledge_nodes kn JOIN subjects s ON s.id = kn.subject_id JOIN exam_profiles ep ON ep.id = s.exam_profile_id WHERE ep.user_id = $1 AND ep.deleted_at IS NULL ORDER BY kn.title LIMIT 60`,
  [owner],
);
console.log('nodes:', nodes.rows?.length);
for (const r of nodes.rows ?? []) console.log('  ', r.id, JSON.stringify(r.title), r.deleted_at ? 'DELETED' : '');

const batches = await neonSql(
  `SELECT id, filename, question_count, created_at FROM import_batches WHERE user_id = $1 ORDER BY created_at DESC LIMIT 10`,
  [owner],
);
console.log('batches:', batches.rows?.length);
for (const r of batches.rows ?? []) console.log('  ', r.id, JSON.stringify(r.filename), r.question_count, r.created_at);

const qc = await neonSql(
  `SELECT count(*)::int AS n FROM questions WHERE owner_user_id = $1 AND deleted_at IS NULL`,
  [owner],
);
console.log('questions owned:', qc.rows?.[0]?.n);
process.exit(0);
