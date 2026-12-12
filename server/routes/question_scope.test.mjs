// server/routes/question_scope.test.mjs
// 题路 TillRoad · m40118：题库 scope（官方题 / 我的私有题）路由层测试
//
// 为什么放在 fake 层（不需要真库）：
//   scope 的全部判定逻辑都在路由层（scope → isOfficial/ownerMode 映射）与
//   仓储层的 where 拼接上，fake 仓储刻意复刻了同一套口径。这样本机无 PG
//   也能跑，CI 里不会因为一个纯分支判断多开一个数据库连接。
//   真库上的同等用例在 server/routes/questions.integration.test.mjs。
//
// 覆盖：
//   1. 默认（不传 scope）只返回官方题；
//   2. scope=official 只返回官方题；
//   3. scope=mine 只返回当前 token 用户自己的私有题；
//   4. scope=all 返回官方题 + 自己的私有题（不含别人的私有题）；
//   5. 响应每道题都带 is_official 字段；
//   6. 非法 scope 回落成默认 official（不 400）。

import { test } from 'node:test';
import assert from 'node:assert/strict';

import { createApp } from '../index.mjs';
import { createFakeRepos } from '../_fake_repos.mjs';

const TOKEN_A = 'tk_scope_a';
const TOKEN_B = 'tk_scope_b';
const USER_A = 'user-scope-a';
const USER_B = 'user-scope-b';

/** 造一个 app：注入 fake 仓储 + 一组 token。 */
async function startServer(t) {
  // ★ TOKENS 在 createApp 时就被读进闭包，必须先设。t.after 里恢复，
  //   避免把 token 泄漏给同进程里随后跑的其它测试文件（--test-concurrency=1 串行）。
  const prevTokens = process.env.TOKENS;
  process.env.TOKENS = `${TOKEN_A}:${USER_A},${TOKEN_B}:${USER_B}`;
  t.after(() => {
    if (prevTokens === undefined) delete process.env.TOKENS;
    else process.env.TOKENS = prevTokens;
  });

  const repos = createFakeRepos();
  repos.questions.seedRows([
    // 官方题：owner 为空 + is_official=true
    { id: 'q-off-1', type: 'choice', stem: '官方题一', owner_user_id: null, is_official: true, deleted_at: null },
    { id: 'q-off-2', type: 'choice', stem: '官方题二', owner_user_id: null, is_official: true, deleted_at: null },
    // A 的私有题
    { id: 'q-a-1', type: 'fill', stem: 'A 的私有题一', owner_user_id: USER_A, is_official: false, deleted_at: null },
    { id: 'q-a-2', type: 'fill', stem: 'A 的私有题二', owner_user_id: USER_A, is_official: false, deleted_at: null },
    // B 的私有题
    { id: 'q-b-1', type: 'choice', stem: 'B 的私有题', owner_user_id: USER_B, is_official: false, deleted_at: null },
  ]);

  const app = createApp({ repos });
  await new Promise((resolve) => app.server.listen(0, '127.0.0.1', resolve));
  t.after(() => app.close());
  return `http://127.0.0.1:${app.server.address().port}`;
}

/** GET 一个 /questions 列表，返回 { status, data }。 */
async function list(base, path, token) {
  const headers = token ? { Authorization: `Bearer ${token}` } : {};
  const res = await fetch(base + path, { headers });
  const text = await res.text();
  let data = null;
  try {
    data = text ? JSON.parse(text) : null;
  } catch {
    data = text;
  }
  return { status: res.status, data };
}

const ids = (r) => r.data.items.map((q) => q.id).sort();

test('m40118：GET /questions 默认只返回官方题', async (t) => {
  const base = await startServer(t);
  const r = await list(base, '/questions?limit=50', TOKEN_A);
  assert.equal(r.status, 200, JSON.stringify(r.data));
  assert.deepEqual(ids(r), ['q-off-1', 'q-off-2'], '默认应只有官方题，不含任何私有题');
});

test('m40118：scope=official 只返回官方题（A/B 看到的一样）', async (t) => {
  const base = await startServer(t);
  const ra = await list(base, '/questions?scope=official&limit=50', TOKEN_A);
  const rb = await list(base, '/questions?scope=official&limit=50', TOKEN_B);
  assert.equal(ra.status, 200, JSON.stringify(ra.data));
  assert.equal(rb.status, 200, JSON.stringify(rb.data));
  assert.deepEqual(ids(ra), ['q-off-1', 'q-off-2']);
  assert.deepEqual(ids(rb), ['q-off-1', 'q-off-2'], '官方题对所有人一致');
});

test('m40118：scope=mine 只返回自己的私有题（不含公共题、不含别人的）', async (t) => {
  const base = await startServer(t);
  const ra = await list(base, '/questions?scope=mine&limit=50', TOKEN_A);
  assert.equal(ra.status, 200, JSON.stringify(ra.data));
  assert.deepEqual(ids(ra), ['q-a-1', 'q-a-2'], 'A 的「我的题」只有自己的 2 道私有题');
  assert.ok(
    ra.data.items.every((q) => q.owner_user_id === USER_A && q.is_official === false),
    'scope=mine 的每道题都应属于自己且 is_official=false',
  );

  const rb = await list(base, '/questions?scope=mine&limit=50', TOKEN_B);
  assert.deepEqual(ids(rb), ['q-b-1'], 'B 看不到 A 的私有题');
});

test('m40118：scope=all 返回官方题 + 自己的私有题', async (t) => {
  const base = await startServer(t);
  const ra = await list(base, '/questions?scope=all&limit=50', TOKEN_A);
  assert.equal(ra.status, 200, JSON.stringify(ra.data));
  assert.deepEqual(ids(ra), ['q-a-1', 'q-a-2', 'q-off-1', 'q-off-2']);

  const rb = await list(base, '/questions?scope=all&limit=50', TOKEN_B);
  assert.deepEqual(ids(rb), ['q-b-1', 'q-off-1', 'q-off-2'], 'B 的 all 里没有 A 的私有题');
});

test('m40118：响应里每道题都带 is_official 字段', async (t) => {
  const base = await startServer(t);
  const r = await list(base, '/questions?scope=all&limit=50', TOKEN_A);
  assert.equal(r.status, 200, JSON.stringify(r.data));
  for (const q of r.data.items) {
    assert.equal(typeof q.is_official, 'boolean', `题目 ${q.id} 缺 is_official`);
  }
  const official = r.data.items.filter((q) => q.is_official).map((q) => q.id).sort();
  assert.deepEqual(official, ['q-off-1', 'q-off-2'], '官方题的 is_official 应为 true');
});

test('m40118：非法 scope 回落成默认 official，不报 400', async (t) => {
  const base = await startServer(t);
  const r = await list(base, '/questions?scope=bogus&limit=50', TOKEN_A);
  assert.equal(r.status, 200, JSON.stringify(r.data));
  assert.deepEqual(ids(r), ['q-off-1', 'q-off-2'], '脏值不应把列表打宽成「全部」');
});

test('m40118：scope 与既有筛选维度叠加（scope=all&type=fill）', async (t) => {
  const base = await startServer(t);
  const r = await list(base, '/questions?scope=all&type=fill&limit=50', TOKEN_A);
  assert.equal(r.status, 200, JSON.stringify(r.data));
  assert.deepEqual(ids(r), ['q-a-1', 'q-a-2'], 'type 过滤在 scope 之上继续生效');
});
