// 核查远程 Neon（线上后端实际使用的库）是否具备导入所需的表/列。
import { neonSql } from './.tmp-neon-client.mjs';

const q = async (sql) => {
  try {
    const r = await neonSql(sql);
    return r.rows;
  } catch (e) {
    return [{ ERROR: `${e.code}: ${e.message}` }];
  }
};

console.log('--- 表清单 ---');
console.table(await q(`SELECT table_name FROM information_schema.tables WHERE table_schema='public' ORDER BY table_name`));

console.log('--- questions 列 ---');
console.table(await q(`SELECT column_name, data_type, is_nullable FROM information_schema.columns WHERE table_schema='public' AND table_name='questions' ORDER BY ordinal_position`));

console.log('--- import_batches 是否存在 ---');
console.table(await q(`SELECT to_regclass('public.import_batches') AS t`));

console.log('--- 相关索引 ---');
console.table(await q(`SELECT indexname FROM pg_indexes WHERE schemaname='public' AND (tablename='questions' OR tablename='import_batches') ORDER BY indexname`));

console.log('--- users 里测试 token 对应的用户 ---');
console.table(await q(`SELECT id, username FROM users WHERE id='11111111-1111-4111-8111-111111111111'`));
