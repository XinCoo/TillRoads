// 关键怀疑：questions.difficulty 是枚举；若远程枚举缺 'medium' 等值，导入会抛 22P02 → 500。
import { neonSql } from './.tmp-neon-client.mjs';

const q = async (label, sql) => {
  console.log(`--- ${label} ---`);
  try {
    const r = await neonSql(sql);
    console.table(r.rows);
  } catch (e) {
    console.log(`ERROR ${e.code}: ${e.message}`);
  }
};

// 1) difficulty 列到底是什么枚举类型
await q(
  'questions.difficulty 的 udt_name',
  `SELECT column_name, udt_schema, udt_name FROM information_schema.columns
   WHERE table_schema='public' AND table_name='questions' AND column_name IN ('difficulty','source')`,
);

// 2) 该枚举的全部取值
await q(
  'difficulty 枚举取值',
  `SELECT t.typname, e.enumlabel FROM pg_type t JOIN pg_enum e ON e.enumtypid=t.oid
   WHERE t.typname IN (
     SELECT udt_name FROM information_schema.columns
     WHERE table_schema='public' AND table_name='questions' AND column_name='difficulty')
   ORDER BY e.enumsortorder`,
);

// 3) 现库里 difficulty 分布（说明哪些值是被接受的）
await q(
  'questions.difficulty 实际分布',
  `SELECT difficulty::text AS difficulty, count(*) AS n FROM questions GROUP BY 1 ORDER BY n DESC`,
);

// 4) 目标库 enum 里有没有 medium / easy / hard
await q(
  '直接试 cast，看哪个值不合法',
  `SELECT 'easy'::text AS v`,
);
