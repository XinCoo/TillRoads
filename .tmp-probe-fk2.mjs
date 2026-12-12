import { neonSql } from "./.tmp-neon-client.mjs";
const fk = await neonSql(`SELECT tc.table_name, kcu.column_name, ccu.table_name AS ref_table, ccu.column_name AS ref_column, tc.constraint_name
FROM information_schema.table_constraints tc
JOIN information_schema.key_column_usage kcu ON kcu.constraint_name = tc.constraint_name AND kcu.table_schema = tc.table_schema
JOIN information_schema.constraint_column_usage ccu ON ccu.constraint_name = tc.constraint_name AND ccu.table_schema = tc.table_schema
WHERE tc.constraint_type='FOREIGN KEY' AND tc.table_name IN ('questions','import_batches','subjects','knowledge_nodes')`);
console.log(JSON.stringify(fk.rows, null, 1));
const owners = await neonSql(`SELECT owner_user_id::text AS owner, count(*)::int n FROM questions WHERE deleted_at IS NULL GROUP BY 1 ORDER BY n DESC`);
console.log("owners", JSON.stringify(owners.rows));
const missing = await neonSql(`SELECT DISTINCT q.owner_user_id::text AS owner FROM questions q LEFT JOIN users u ON u.id=q.owner_user_id WHERE q.owner_user_id IS NOT NULL AND u.id IS NULL`);
console.log("owners missing in users", JSON.stringify(missing.rows));
const recent = await neonSql(`SELECT id, owner_user_id::text AS owner, import_filename, created_at FROM questions WHERE import_filename IS NOT NULL ORDER BY created_at DESC LIMIT 5`);
console.log("recent imported", JSON.stringify(recent.rows));
