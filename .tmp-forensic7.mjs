import { neonSql } from './.tmp-neon-client.mjs';
const q = async (label, sql) => { for (let i=0;i<4;i++){ try { const r = await neonSql(sql); console.log(label, JSON.stringify(r.rows,null,1)); return; } catch(e){ if(i===3) console.log(label,'ERR',e.code,e.message); else await new Promise(r=>setTimeout(r,1200)); } } };
await q('idx', "SELECT tablename, indexname, indexdef FROM pg_indexes WHERE schemaname='public' AND tablename IN ('subjects','knowledge_nodes','questions','import_batches') ORDER BY tablename, indexname");
