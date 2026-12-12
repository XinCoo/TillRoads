import { neonSql } from './.tmp-neon-client.mjs';

for (const t of ['exam_profiles', 'subjects', 'knowledge_nodes', 'import_batches', 'question_hidden']) {
  const r = await neonSql(
    `SELECT column_name, data_type FROM information_schema.columns WHERE table_name = $1 ORDER BY ordinal_position`,
    [t],
  );
  console.log(`--- ${t}:`, (r.rows ?? []).map((c) => c.column_name).join(', '));
}
process.exit(0);
