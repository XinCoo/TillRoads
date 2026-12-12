import { neonSql } from "./.tmp-neon-client.mjs";
const r = await neonSql(`SELECT * FROM migrations ORDER BY id`).catch(e=>({rows:[{err:e.code}]}));
console.log("migrations table:", JSON.stringify(r.rows));
const ib = await neonSql(`SELECT count(*)::int n FROM import_batches`);
console.log("import_batches rows", JSON.stringify(ib.rows));
const qh = await neonSql(`SELECT count(*)::int n FROM question_hidden`);
console.log("question_hidden rows", JSON.stringify(qh.rows));
