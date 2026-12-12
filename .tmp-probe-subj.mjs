import { neonSql } from "./.tmp-neon-client.mjs";
const s = await neonSql(`SELECT s.id::text, s.name, s.deleted_at IS NOT NULL AS deleted, p.user_id::text AS owner
FROM subjects s JOIN exam_profiles p ON p.id = s.exam_profile_id ORDER BY s.name`);
console.log("subjects:", JSON.stringify(s.rows, null, 1));
const n = await neonSql(`SELECT count(*)::int n FROM knowledge_nodes WHERE deleted_at IS NULL`);
console.log("live nodes:", JSON.stringify(n.rows));
