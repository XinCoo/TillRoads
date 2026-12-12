import { neonSql } from './.tmp-neon-client.mjs';
const q = async (label, sql) => { try { const r = await neonSql(sql); console.log(label, JSON.stringify(r.rows)); } catch(e){ console.log(label, 'ERR', e.message); } };
await q('IB_COLS', `SELECT column_name, data_type, is_nullable, column_default FROM information_schema.columns WHERE table_name='import_batches' ORDER BY ordinal_position`);
await q('QM_COLS', `SELECT column_name FROM information_schema.columns WHERE table_name='question_mastery' ORDER BY 1`);
await q('QH_COLS', `SELECT column_name FROM information_schema.columns WHERE table_name='question_hidden' ORDER BY 1`);
await q('SUBJ_COLS', `SELECT column_name FROM information_schema.columns WHERE table_name='subjects' ORDER BY ordinal_position`);
