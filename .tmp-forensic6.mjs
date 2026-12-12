import { neonSql } from './.tmp-neon-client.mjs';
const q = async (label, sql) => { for (let i=0;i<4;i++){ try { const r = await neonSql(sql); console.log(label, JSON.stringify(r.rows)); return; } catch(e){ if(i===3) console.log(label,'ERR',e.code,e.message); else await new Promise(r=>setTimeout(r,1200)); } } };
await q('subjects', "SELECT id, user_id, name, kind FROM subjects WHERE deleted_at IS NULL ORDER BY user_id, name");
await q('nodes', "SELECT count(*) n, subject_id FROM knowledge_nodes WHERE deleted_at IS NULL GROUP BY 2 LIMIT 10");
