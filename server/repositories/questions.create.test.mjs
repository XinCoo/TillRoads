// server/repositories/questions.create.test.mjs
// m40118 回归：create() 的列白名单与 VALUES 必须逐列对齐（insertRow 按位置绑定）。
// 用 PGlite 跑真实 SQL：任何列/值错位都会让建题报 22P02/23502，而不是静默写错。
import { test } from 'node:test';
import assert from 'node:assert/strict';
import { createPool } from '../../.tmp-pglite-pool.mjs';
import { withTransaction } from './base.mjs';
import { create, WRITABLE_COLUMNS } from './questions.mjs';
import { FULL_SCHEMA_SQL } from '../db/test_schema.mjs';

test('m40118：create() 逐列对齐——官方标记/批次档案/答案全部正确落库', async () => {
  const pool = createPool();
  try {
    await pool.query(FULL_SCHEMA_SQL);
    await pool.query("INSERT INTO users (id, created_at, version) VALUES ('22222222-2222-4222-8222-222222222222', now(), 1)");
    const input = {
      source: 'manual', type: 'choice', stem: '列对齐回归题', answer: 'A',
      content_hash: 'align-test-1', is_official: true, batch_id: '11111111-1111-4111-8111-111111111111',
      import_filename: 'align.json', imported_at: '2025-01-01T00:00:00Z',
    };
    let row;
    await withTransaction(pool, async (client) => { row = await create(client, input); });
    assert.equal(row.owner_user_id, null);
    assert.equal(row.is_official, true, '公共题应推导为官方题');
    assert.equal(row.answer, 'A', 'answer 不应与其他列串位');
    assert.equal(row.batch_id, input.batch_id, 'batch_id 应正确落库');
    assert.equal(row.import_filename, input.import_filename, 'import_filename 应正确落库');
    assert.equal(row.imported_at instanceof Date || typeof row.imported_at === 'string', true);
    // 列顺序断言：is_official 必须在 owner_user_id 之后、批次三列之前
    const cols = WRITABLE_COLUMNS;
    assert.deepEqual(cols.slice(-5), ['owner_user_id', 'is_official', 'batch_id', 'import_filename', 'imported_at']);
    // 私有题：官方标记为 false
    let priv;
    await withTransaction(pool, async (client) => {
      priv = await create(client, { ...input, stem: '私有回归题', content_hash: 'align-test-2', owner_user_id: '22222222-2222-4222-8222-222222222222' });
    });
    assert.equal(priv.is_official, false, '私有题不应被标为官方题');
  } finally {
    await pool.end();
  }
});

test('42P08 回归：owner_user_id 为 NULL 的 INSERT 必须显式 ::uuid（$n IS NULL 无法推断类型）', async () => {
  const pool = createPool();
  try {
    await pool.query(FULL_SCHEMA_SQL);
    const c = await pool.connect();
    try {
      // 这正是各 makeQuestion 的写法：同一参数既写 owner_user_id 又用于 `$n IS NULL` 推导 is_official。
      // 不给 `$n::uuid` 时 PG 报 42P08 could not determine data type of parameter。
      const r = await c.query(
        `INSERT INTO questions
           (source, subject_id, type, stem, options, answer, content_hash, owner_user_id, is_official)
         VALUES ('import', NULL, 'choice', '42P08 回归题', $1::jsonb, 'A', 'align-null-1', $2, $2::uuid IS NULL)
         RETURNING id, owner_user_id, is_official, options`,
        [JSON.stringify([{ key: 'A', text: '甲' }]), null],
      );
      const row = r.rows[0];
      assert.equal(row.owner_user_id, null, 'owner_user_id 应落库为 NULL');
      assert.equal(row.is_official, true, 'owner_user_id 为 NULL 应推导出官方题 is_official=true');
      assert.deepEqual(row.options, [{ key: 'A', text: '甲' }], 'options jsonb 应正确解析');
    } finally {
      c.release();
    }
  } finally {
    await pool.end();
  }
});