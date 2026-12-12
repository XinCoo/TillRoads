import { neonSql } from './.tmp-neon-client.mjs';
const q = async (label, sql, params=[], tries=3) => {
  for (let i=0;i<tries;i++) {
    try { const r = await neonSql(sql, params); console.log(label, JSON.stringify(r.rows)); return; }
    catch (e) { if (i===tries-1) console.log(label, 'ERR', e.code, e.message); else await new Promise(r=>setTimeout(r,1500)); }
  }
};
await q('cols', "SELECT column_name, data_type FROM information_schema.columns WHERE table_name='questions' ORDER BY ordinal_position");
await q('mig', "SELECT name FROM migrations ORDER BY 1");
await q('tables', "SELECT table_name FROM information_schema.tables WHERE table_schema='public' ORDER BY 1");
