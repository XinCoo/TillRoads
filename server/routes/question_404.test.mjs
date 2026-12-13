// server/routes/question_404.test.mjs
// 题路 TillRoad · m46910：`GET /questions/:id` 收到非 uuid 时必须回 404
//
// 背景（线上反馈的同一类坑）：
//   `questions.id` 是 uuid 列。路径里塞一个非 uuid 的段（手拼 id、前端缓存脏值、
//   或者把 `/questions/types` 这种不存在的子资源当单题详情）会让仓储层拿字符串
//   去比 uuid 列，PG 抛 22P02 invalid input syntax for type uuid。
//   而 `httpError` 刻意把**所有** SQLSTATE 一律归成 500 {error:'internal'}
//   （死锁 40P01 / 连接中断 08006 确实是服务端故障，不该降成 4xx 让客户端改参数），
//   于是「这道题不存在」被糊成了「服务端炸了」——客户端只能显示「后端返回 500」。
//
// 修复口径：在 server/routes/questions.mjs 的 `seg.length === 2` 分支里，
//   先把非 uuid 的 id 判掉，直接回 404 {error:'not_found', resource:'questions'}。
//   合法 uuid 但库里没有的情况仍由仓储层的 requireRow 回 404，两条路径形状一致。
//
// 为什么放 fake 层：本文件只验证「路由层拦不拦」，判定完全发生在进仓储之前，
//   不需要真库。真库上的同等用例在 server/routes/questions.integration.test.mjs。
//
// 覆盖：
//   1) 非 uuid 的短段（'types'）→ 404，不是 500
//   2) 含非法字符的段（'not-a-uuid'）→ 404
//   3) 与固定字面量分支同形的 'batch'（GET）→ 404（不能落到 :id 分支）
//   4) 合法 uuid 的读写路径（存在 → 200、不存在 → 404、越权 → 404）在本层测不了：
//      getQuestion/updateQuestion/deleteQuestion 走的是模块级 qRepo + ctx.pool，
//      fake 仓储的 questions 对象没有 getById。这部分由真库集成测试
//      server/routes/questions.integration.test.mjs:592-660 覆盖。

import { test } from 'node:test';
import assert from 'node:assert/strict';

import { createApp } from '../index.mjs';
import { createFakeRepos } from '../_fake_repos.mjs';

const TOKEN_A = 'tk_404_a';
const USER_A = 'user-404-a';

/** 造一个 app：注入 fake 仓储 + 一组 token。 */
async function startServer(t) {
  // TOKENS 在 createApp 时被读进闭包，必须先设；t.after 恢复，
  // 避免泄漏给同进程随后跑的其它测试文件（--test-concurrency=1 串行）。
  const prevTokens = process.env.TOKENS;
  process.env.TOKENS = `${TOKEN_A}:${USER_A}`;
  t.after(() => {
    if (prevTokens === undefined) delete process.env.TOKENS;
    else process.env.TOKENS = prevTokens;
  });

  const repos = createFakeRepos();

  const app = createApp({ repos });
  await new Promise((resolve) => app.server.listen(0, '127.0.0.1', resolve));
  t.after(() => app.close());
  return `http://127.0.0.1:${app.server.address().port}`;
}

/** GET 一个路径，返回 { status, data }。 */
async function get(base, path) {
  const res = await fetch(base + path, { headers: { Authorization: `Bearer ${TOKEN_A}` } });
  const text = await res.text();
  let data = null;
  try {
    data = text ? JSON.parse(text) : null;
  } catch {
    data = text;
  }
  return { status: res.status, data };
}

test('m46910：GET /questions/types（非 uuid）回 404 而不是 500', async (t) => {
  const base = await startServer(t);
  const r = await get(base, '/questions/types');
  assert.equal(r.status, 404, `期望 404，实际 ${r.status}：${JSON.stringify(r.data)}`);
  assert.equal(r.data.error, 'not_found');
  assert.equal(r.data.resource, 'questions');
  assert.equal(r.data.id, 'types');
});

test('m46910：GET /questions/not-a-uuid 回 404', async (t) => {
  const base = await startServer(t);
  const r = await get(base, '/questions/not-a-uuid');
  assert.equal(r.status, 404, JSON.stringify(r.data));
  assert.equal(r.data.error, 'not_found');
  assert.equal(r.data.id, 'not-a-uuid');
});

test('m46910：GET /questions/batch 回 404（不落到 :id 分支，也不是 500）', async (t) => {
  const base = await startServer(t);
  const r = await get(base, '/questions/batch');
  // 'batch' 只对 DELETE / PATCH 有语义；GET 到它既不是资源也不是合法 id。
  assert.equal(r.status, 404, JSON.stringify(r.data));
  assert.equal(r.data.id, 'batch');
});

