// server/routes/auth_verify.integration.test.mjs
// 题路 TillRoad · m53225 验证门禁 + 设备管理的真实 PG 集成测试
//
// 覆盖：
//   1) token 有效 + 许可未过期 + 新设备 → 200 + 注册设备（device_count 1）
//   2) 同设备重复验证 → 200，不占新名额（device_count 仍 1，last_used_at 刷新）
//   3) 连续登记 3 台不同设备 → 都 200，device_count=3
//   4) 3 台已满 + 第 4 台新设备 → 409 device_limit_exceeded，带 devices 列表与 max=3
//   5) 已满时「已登记设备」再次验证 → 仍 200（刷新，不算新设备）
//   6) 删除一台设备后，第 4 台重新验证 → 200
//   7) 许可过期（license_expires_at 设为过去）→ 403 license_expired
//   8) 许可为 NULL → 403 license_expired
//   9) 删除别人的设备 → 404，且别人设备仍在
//  10) 删除自己的设备 → 200 {deleted:true}，列表少一台
//  11) 删除不存在的设备 / 非 uuid 的 id → 404（不是 500）
//  12) GET /auth/verify-status → 当前用户的 license_expires_at + 设备列表
//  13) 无 token → 三个端点都 401
//  14) POST /auth/verify 缺 device_id → 400 invalid_device_id
//  15) 并发验证 3 台新设备 → 恰好 3 个 200、0 个 409（FOR UPDATE 串行化）
//
// 只有 RUN_PG_INTEGRATION=1 才跑，CI 会设。

import { test, before, after } from 'node:test';
import assert from 'node:assert/strict';

import { createPool } from '../db/pool.mjs';
import { withTransaction } from '../repositories/base.mjs';
import { createApp } from '../index.mjs';
import { FULL_SCHEMA_SQL } from '../db/test_schema.mjs';

const RUN = process.env.RUN_PG_INTEGRATION === '1';
const skipOpt = RUN
  ? {}
  : { skip: '本机无 PG；设 RUN_PG_INTEGRATION=1 才运行（CI 会设）' };

const TOKEN_A = 'tk_lic_a';
const TOKEN_B = 'tk_lic_b';
const TOKEN_EXPIRED = 'tk_lic_expired';
const TOKEN_NULL = 'tk_lic_null';

let pool;
let app;
let base;
let userA;
let userB;
let userExpired;
let userNull;

async function req(method, path, body, token) {
  const init = { method };
  if (body !== undefined) {
    init.headers = { 'Content-Type': 'application/json' };
    init.body = JSON.stringify(body);
  }
  if (token) init.headers = { ...(init.headers ?? {}), Authorization: `Bearer ${token}` };
  const res = await fetch(base + path, init);
  const text = await res.text();
  let data = null;
  try {
    data = text ? JSON.parse(text) : null;
  } catch {
    data = text;
  }
  return { status: res.status, data };
}

async function makeUser(c, nickname, licenseSql) {
  const u = await c.query(
    `INSERT INTO users (nickname, timezone, role)
     VALUES ($1, 'Asia/Shanghai', 'student') RETURNING id`,
    [nickname],
  );
  const userId = u.rows[0].id;
  if (licenseSql) {
    await c.query(`UPDATE users SET license_expires_at = ${licenseSql} WHERE id = $1`, [userId]);
  }
  return userId;
}

/** 清空某用户的设备（用例之间隔离；每个用例自己登记自己的设备）。 */
async function clearDevices(userId) {
  await withTransaction(pool, async (client) => {
    await client.query('DELETE FROM user_devices WHERE user_id = $1', [userId]);
  });
}

before(async () => {
  if (!RUN) return;
  pool = createPool();
  try {
    await withTransaction(pool, async (client) => {
      await client.query(FULL_SCHEMA_SQL);
    });
  } catch (err) {
    throw new Error(`before: 执行 schema 失败（已回滚）—— ${err.message}`);
  }

  const c = await pool.connect();
  try {
    userA = await makeUser(c, '许可用户A', "now() + interval '30 days'");
    userB = await makeUser(c, '许可用户B', "now() + interval '30 days'");
    userExpired = await makeUser(c, '许可用户过期', "now() - interval '1 day'");
    userNull = await makeUser(c, '许可用户NULL', null);
  } finally {
    c.release();
  }

  process.env.TOKENS = `${TOKEN_A}:${userA},${TOKEN_B}:${userB},${TOKEN_EXPIRED}:${userExpired},${TOKEN_NULL}:${userNull}`;
  app = createApp({ pool });
  await new Promise((resolve) => app.server.listen(0, '127.0.0.1', resolve));
  base = `http://127.0.0.1:${app.server.address().port}`;
});

after(async () => {
  if (!RUN || !app) return;
  const c = await pool.connect();
  let cleanupFailure = null;
  try {
    const ids = [userA, userB, userExpired, userNull].filter(Boolean);
    await c.query('DELETE FROM user_devices WHERE user_id = ANY($1::uuid[])', [ids]);
    await c.query('DELETE FROM users WHERE id = ANY($1::uuid[])', [ids]);
  } catch (cleanupError) {
    cleanupFailure = cleanupError;
  } finally {
    c.release();
  }
  try {
    await new Promise((resolve) => app.close(resolve));
  } finally {
    await pool.end();
    delete process.env.TOKENS;
  }
  if (cleanupFailure) {
    throw new Error(`after(): 清理数据失败: ${cleanupFailure.message}`);
  }
});

test('token 有效 + 许可未过期 + 新设备 → 200 并登记设备', skipOpt, async () => {
  await clearDevices(userA);
  const r = await req('POST', '/auth/verify', { device_id: 'dev-new-1', device_name: 'Android 13 · Pixel 6' }, TOKEN_A);
  assert.equal(r.status, 200, JSON.stringify(r.data));
  assert.equal(r.data.device_count, 1);
  assert.equal(r.data.devices.length, 1);
  assert.equal(r.data.devices[0].device_id, 'dev-new-1');
  assert.equal(r.data.devices[0].device_name, 'Android 13 · Pixel 6');
  assert.equal(typeof r.data.license_expires_at, 'string');
  assert.ok(r.data.devices[0].id);
  assert.ok(r.data.devices[0].last_used_at);

  // 真库校验：确实写入 user_devices
  const c = await pool.connect();
  try {
    const db = await c.query('SELECT COUNT(*)::int AS n FROM user_devices WHERE user_id = $1', [userA]);
    assert.equal(db.rows[0].n, 1);
  } finally {
    c.release();
  }
});

test('同设备重复验证 → 200，不占新名额（device_count 仍 1）', skipOpt, async () => {
  await clearDevices(userA);
  const first = await req('POST', '/auth/verify', { device_id: 'dev-same', device_name: 'Phone' }, TOKEN_A);
  assert.equal(first.status, 200, JSON.stringify(first.data));
  const second = await req('POST', '/auth/verify', { device_id: 'dev-same', device_name: 'Phone 改名' }, TOKEN_A);
  assert.equal(second.status, 200, JSON.stringify(second.data));
  assert.equal(second.data.device_count, 1);
  assert.equal(second.data.devices.length, 1);
});

test('3 台设备已满 + 新设备 → 409 device_limit_exceeded（带 devices 与 max=3）', skipOpt, async () => {
  await clearDevices(userA);
  for (const id of ['dev-a1', 'dev-a2', 'dev-a3']) {
    const r = await req('POST', '/auth/verify', { device_id: id }, TOKEN_A);
    assert.equal(r.status, 200, JSON.stringify(r.data));
  }
  const fourth = await req('POST', '/auth/verify', { device_id: 'dev-a4' }, TOKEN_A);
  assert.equal(fourth.status, 409, JSON.stringify(fourth.data));
  assert.equal(fourth.data.error, 'device_limit_exceeded');
  assert.equal(fourth.data.max, 3);
  assert.equal(fourth.data.devices.length, 3);
  const ids = fourth.data.devices.map((d) => d.device_id).sort();
  assert.deepEqual(ids, ['dev-a1', 'dev-a2', 'dev-a3']);
  for (const d of fourth.data.devices) {
    assert.ok(d.id && d.device_id && 'device_name' in d && 'last_used_at' in d);
    assert.ok(!('user_id' in d), '设备对象不应泄漏 user_id');
  }
  // 被拒的第 4 台不应落库
  const check = await req('GET', '/auth/verify-status', undefined, TOKEN_A);
  assert.equal(check.status, 200, JSON.stringify(check.data));
  assert.equal(check.data.device_count, 3);
  assert.equal(check.data.devices.some((d) => d.device_id === 'dev-a4'), false);
});

test('已满 3 台时「已登记设备」再次验证 → 仍 200', skipOpt, async () => {
  await clearDevices(userA);
  for (const id of ['dev-b1', 'dev-b2', 'dev-b3']) {
    const r = await req('POST', '/auth/verify', { device_id: id }, TOKEN_A);
    assert.equal(r.status, 200, JSON.stringify(r.data));
  }
  const again = await req('POST', '/auth/verify', { device_id: 'dev-b2' }, TOKEN_A);
  assert.equal(again.status, 200, JSON.stringify(again.data));
  assert.equal(again.data.device_count, 3);
});

test('删除设备后重新验证 → 200，新设备占用释放出的名额', skipOpt, async () => {
  await clearDevices(userA);
  const registered = [];
  for (const id of ['dev-c1', 'dev-c2', 'dev-c3']) {
    const r = await req('POST', '/auth/verify', { device_id: id }, TOKEN_A);
    assert.equal(r.status, 200, JSON.stringify(r.data));
    registered.push(r.data.devices.find((d) => d.device_id === id));
  }
  const blocked = await req('POST', '/auth/verify', { device_id: 'dev-c4' }, TOKEN_A);
  assert.equal(blocked.status, 409);

  // 用户在 409 弹窗里选了 dev-c1 删除
  const target = registered.find((d) => d.device_id === 'dev-c1');
  const del = await req('DELETE', `/user-devices/${target.id}`, undefined, TOKEN_A);
  assert.equal(del.status, 200, JSON.stringify(del.data));
  assert.equal(del.data.deleted, true);

  const retry = await req('POST', '/auth/verify', { device_id: 'dev-c4' }, TOKEN_A);
  assert.equal(retry.status, 200, JSON.stringify(retry.data));
  assert.equal(retry.data.device_count, 3);
  assert.equal(retry.data.devices.some((d) => d.device_id === 'dev-c4'), true);
  assert.equal(retry.data.devices.some((d) => d.device_id === 'dev-c1'), false);
});

test('许可过期（license_expires_at 为过去）→ 403 license_expired，且不登记设备', skipOpt, async () => {
  await clearDevices(userExpired);
  const r = await req('POST', '/auth/verify', { device_id: 'dev-exp-1' }, TOKEN_EXPIRED);
  assert.equal(r.status, 403, JSON.stringify(r.data));
  assert.equal(r.data.error, 'license_expired');
  assert.equal(r.data.license_expires_at !== null, true); // 过去的时间也应回显
  const c = await pool.connect();
  try {
    const db = await c.query('SELECT COUNT(*)::int AS n FROM user_devices WHERE user_id = $1', [userExpired]);
    assert.equal(db.rows[0].n, 0);
  } finally {
    c.release();
  }
});

test('许可为 NULL → 403 license_expired', skipOpt, async () => {
  await clearDevices(userNull);
  const r = await req('POST', '/auth/verify', { device_id: 'dev-null-1' }, TOKEN_NULL);
  assert.equal(r.status, 403, JSON.stringify(r.data));
  assert.equal(r.data.error, 'license_expired');
  assert.equal(r.data.license_expires_at, null);
});

test('删除别人的设备 → 404，且对方设备仍在', skipOpt, async () => {
  await clearDevices(userA);
  await clearDevices(userB);
  const reg = await req('POST', '/auth/verify', { device_id: 'dev-b-own' }, TOKEN_B);
  assert.equal(reg.status, 200, JSON.stringify(reg.data));
  const victim = reg.data.devices[0];

  const r = await req('DELETE', `/user-devices/${victim.id}`, undefined, TOKEN_A);
  assert.equal(r.status, 404, JSON.stringify(r.data));
  assert.equal(r.data.error, 'not_found');

  const bStatus = await req('GET', '/auth/verify-status', undefined, TOKEN_B);
  assert.equal(bStatus.status, 200, JSON.stringify(bStatus.data));
  assert.equal(bStatus.data.device_count, 1);
  assert.equal(bStatus.data.devices[0].id, victim.id);
});

test('删除自己的设备 → 200 {deleted:true}，列表少一台', skipOpt, async () => {
  await clearDevices(userB);
  const r1 = await req('POST', '/auth/verify', { device_id: 'dev-b-1', device_name: 'One' }, TOKEN_B);
  assert.equal(r1.status, 200, JSON.stringify(r1.data));
  const r2 = await req('POST', '/auth/verify', { device_id: 'dev-b-2', device_name: 'Two' }, TOKEN_B);
  assert.equal(r2.status, 200, JSON.stringify(r2.data));
  assert.equal(r2.data.device_count, 2);

  const target = r2.data.devices.find((d) => d.device_id === 'dev-b-1');
  const del = await req('DELETE', `/user-devices/${target.id}`, undefined, TOKEN_B);
  assert.equal(del.status, 200, JSON.stringify(del.data));
  assert.equal(del.data.deleted, true);

  const status = await req('GET', '/auth/verify-status', undefined, TOKEN_B);
  assert.equal(status.data.device_count, 1);
  assert.equal(status.data.devices[0].device_id, 'dev-b-2');

  // 再删一次同一台 → 404
  const again = await req('DELETE', `/user-devices/${target.id}`, undefined, TOKEN_B);
  assert.equal(again.status, 404);
});

test('删除不存在的设备 / 非 uuid 的 id → 404（不是 500）', skipOpt, async () => {
  const missing = await req('DELETE', '/user-devices/00000000-0000-4000-8000-000000000000', undefined, TOKEN_A);
  assert.equal(missing.status, 404, JSON.stringify(missing.data));
  const bad = await req('DELETE', '/user-devices/not-a-uuid', undefined, TOKEN_A);
  assert.equal(bad.status, 404, JSON.stringify(bad.data));
});

test('GET /auth/verify-status → 当前用户的 license_expires_at + 设备列表', skipOpt, async () => {
  await clearDevices(userA);
  await req('POST', '/auth/verify', { device_id: 'dev-status-1', device_name: 'Status Phone' }, TOKEN_A);
  const r = await req('GET', '/auth/verify-status', undefined, TOKEN_A);
  assert.equal(r.status, 200, JSON.stringify(r.data));
  assert.equal(typeof r.data.license_expires_at, 'string');
  assert.equal(r.data.license_valid, true);
  assert.equal(r.data.device_count, 1);
  assert.equal(r.data.max, 3);
  assert.equal(r.data.devices[0].device_id, 'dev-status-1');
});

test('无 token → /auth/verify、/auth/verify-status、/user-devices/:id 均 401', skipOpt, async () => {
  const a = await req('POST', '/auth/verify', { device_id: 'x' });
  assert.equal(a.status, 401, JSON.stringify(a.data));
  assert.equal(a.data.error, 'unauthorized');
  const b = await req('GET', '/auth/verify-status');
  assert.equal(b.status, 401, JSON.stringify(b.data));
  const c = await req('DELETE', '/user-devices/00000000-0000-4000-8000-000000000000');
  assert.equal(c.status, 401, JSON.stringify(c.data));
});

test('POST /auth/verify 缺 device_id → 400 invalid_device_id', skipOpt, async () => {
  const r = await req('POST', '/auth/verify', {}, TOKEN_A);
  assert.equal(r.status, 400, JSON.stringify(r.data));
  assert.equal(r.data.error, 'invalid_device_id');
});

test('并发验证 3 台新设备 → 恰好 3 个 200、0 个 409（FOR UPDATE 串行化）', skipOpt, async () => {
  await clearDevices(userA);
  const results = await Promise.all([
    req('POST', '/auth/verify', { device_id: 'dev-conc-1' }, TOKEN_A),
    req('POST', '/auth/verify', { device_id: 'dev-conc-2' }, TOKEN_A),
    req('POST', '/auth/verify', { device_id: 'dev-conc-3' }, TOKEN_A),
    req('POST', '/auth/verify', { device_id: 'dev-conc-4' }, TOKEN_A),
  ]);
  const okCount = results.filter((r) => r.status === 200).length;
  const limitCount = results.filter((r) => r.status === 409).length;
  assert.equal(okCount, 3, JSON.stringify(results.map((r) => [r.status, r.data?.error])));
  assert.equal(limitCount, 1, JSON.stringify(results.map((r) => [r.status, r.data?.error])));
  const status = await req('GET', '/auth/verify-status', undefined, TOKEN_A);
  assert.equal(status.data.device_count, 3);
});
