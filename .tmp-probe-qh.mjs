import { neonSql } from "./.tmp-neon-client.mjs";
const qh = await neonSql(`SELECT column_name, data_type FROM information_schema.columns WHERE table_name='question_hidden' ORDER BY ordinal_position`);
console.log("question_hidden columns:", JSON.stringify(qh.rows.map(r=>r.column_name)));
