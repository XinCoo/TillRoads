import { neonSql } from "./.tmp-neon-client.mjs";
const kn = await neonSql(`SELECT column_name, data_type, is_nullable FROM information_schema.columns WHERE table_name='knowledge_nodes' ORDER BY ordinal_position`);
console.log("knowledge_nodes cols:", JSON.stringify(kn.rows.map(r=>`${r.column_name}:${r.data_type}:${r.is_nullable}`)));
const trg = await neonSql(`SELECT event_object_table AS tbl, trigger_name, action_timing, event_manipulation
FROM information_schema.triggers ORDER BY 1,2`);
console.log("triggers:", JSON.stringify(trg.rows, null, 1));
const subj = await neonSql(`SELECT p.user_id::text AS owner, s.id::text, s.name, s.deleted_at IS NOT NULL AS del
FROM subjects s JOIN exam_profiles p ON p.id=s.exam_profile_id
WHERE p.user_id='11111111-1111-4111-8111-111111111111' ORDER BY del, s.name`);
console.log("owner 1111 subjects:", JSON.stringify(subj.rows, null, 1));
