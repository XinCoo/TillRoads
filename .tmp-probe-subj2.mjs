import { neonSql } from "./.tmp-neon-client.mjs";
const subj = await neonSql(`SELECT s.id::text, s.name, s.deleted_at IS NOT NULL AS del, p.status, p.deleted_at IS NOT NULL AS pdel
FROM subjects s JOIN exam_profiles p ON p.id=s.exam_profile_id
WHERE p.user_id='11111111-1111-4111-8111-111111111111' ORDER BY del, s.name`);
for (const r of subj.rows) console.log(r.del, r.pdel, r.status, r.id, r.name);
const defaults = await neonSql(`SELECT column_name, column_default, is_nullable FROM information_schema.columns WHERE table_name='knowledge_nodes' ORDER BY ordinal_position`);
console.log("kn defaults:", JSON.stringify(defaults.rows, null, 1));
