import { neonSql } from './.tmp-neon-client.mjs';
for (const t of ['question_hidden','question_mastery','practice_sessions','practice_answers','defect_questions','assets']) {
  const r = await neonSql(`SELECT to_regclass('public.${t}') AS t`);
  console.log(t, r.rows[0].t);
}
const ep = await neonSql("SELECT column_name FROM information_schema.columns WHERE table_name='exam_profiles' ORDER BY ordinal_position");
console.log('exam_profiles cols:', ep.rows.map(r=>r.column_name).join(', '));
const sq = await neonSql("SELECT column_name FROM information_schema.columns WHERE table_name='subjects' ORDER BY ordinal_position");
console.log('subjects cols:', sq.rows.map(r=>r.column_name).join(', '));
