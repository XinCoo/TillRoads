// 检查 TOKENS 里映射的四个 userId 是否真在 users 表里。
// 若缺失，导入事务第一步 import_batches INSERT 就会撞 user_id 外键（23503），
// 而 httpError 把 SQLSTATE 吞成 500 internal —— 正好对上「预检通、导入 500」。
import { neonSql } from './.tmp-neon-client.mjs';

const IDS = [
  ['tltest001', '11111111-1111-4111-8111-111111111111'],
  ['tltest002', 'cbd8eb64-73d9-44c3-9898-aa2e701e8d84'],
  ['tltest003', '939705ec-7dd1-4b2e-bba4-e18e57175b08'],
  ['tltest004', '50bf600c-b648-4722-9378-160d6711acdf'],
];

const all = await neonSql('SELECT id, nickname, deleted_at FROM users ORDER BY created_at');
console.log('users 表共', all.rowCount, '行：');
for (const r of all.rows) {
  const soft = r.deleted_at ? ` [软删 ${r.deleted_at}]` : '';
  console.log(' ', r.id, '|', r.nickname ?? '(无名)', soft);
}

console.log('\nTOKENS 映射核对：');
const present = new Set(all.rows.map((r) => r.id));
for (const [tok, id] of IDS) {
  console.log(' ', tok, present.has(id) ? 'OK 存在' : '✗ 缺失 → 写入必撞 23503');
}

// 顺带看导入批次现状（判断用户那次 500 有没有留下空批次）
const batches = await neonSql('SELECT user_id, filename, question_count, created_at FROM import_batches ORDER BY created_at DESC LIMIT 10');
console.log('\n最近 10 条 import_batches：', batches.rowCount);
for (const b of batches.rows) console.log(' ', b.created_at, '|', b.filename, '|', b.question_count, '题 | user', b.user_id);

const qCount = await neonSql('SELECT count(*)::int AS n FROM questions');
console.log('\nquestions 总数：', qCount.rows[0].n);
