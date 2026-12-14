// server/routes/auth_verify.mjs
// 题路 TillRoad · m53225：验证门禁（许可有效期）+ 设备管理（每账号最多 3 台设备）
//
// 端点（3 个）：
//   POST   /auth/verify            验证 token + 许可 + 登记/刷新本机设备（客户端门禁调用）
//   GET    /auth/verify-status     读当前用户的许可到期时间与设备列表（前端调试 / 设备管理页）
//   DELETE /user-devices/:id       删除自己名下的一台设备（只能删自己的）
//
// 设计要点：
//   1) 身份只认 Bearer Token 解析出的 authUserId（server/index.mjs 已做 requireBearer），
//      绝不接受 body/query 里传来的 user_id —— 否则就能替别人登记/删除设备。
//   2) 整个「查许可 → 查设备 → 计数 → 插入」在**一个事务**里完成，并且先对 users 行
//      SELECT ... FOR UPDATE：同一账号并发验证 N 台设备时串行化，避免两台同时看到
//      count=2 然后各插一条变成 4 台（竞态超卖）。
//   3) 许可过期判定在 SQL 里用 `license_expires_at <= now()`（数据库时钟为唯一真源）。
//      NULL 同样视为过期。
//   4) 错误码形状与任务书一致：
//        403 { error: 'license_expired', license_expires_at }
//        409 { error: 'device_limit_exceeded', devices: [...], max: 3 }
//        404 { error: 'not_found', ... }  删别人/不存在的设备
//        401 { error: 'unauthorized' }    无 token（TOKENS 未配置时 authUserId 也是 undefined）
//   5) 不建仓储层：与 routes/users.mjs 一样直接用 ctx.pool.query，语义最直白。

import { withTransaction } from '../repositories/base.mjs';
import { fail, ok } from './_http.mjs';

/** 每账号最多登记的设备数。 */
export const MAX_DEVICES = 3;

/** UUID v4/v1... 通用形态，用于在查询前挡掉非 uuid 的 :id（避免 PG 22P02 → 500）。 */
const UUID_RE = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i;

/** device_id / device_name 长度上限（防止超大字符串进表）。 */
const MAX_DEVICE_ID_LEN = 128;
const MAX_DEVICE_NAME_LEN = 120;

/** 把 pg 的 Date / string / null 统一成 ISO-8601 字符串（或 null）。 */
function iso(value) {
  if (value === null || value === undefined) return null;
  if (value instanceof Date) return value.toISOString();
  return String(value);
}

/** 设备行 → API 形状（严格只下发白名单字段）。 */
function toDevice(row) {
  return {
    id: row.id,
    device_id: row.device_id,
    device_name: row.device_name ?? null,
    last_used_at: iso(row.last_used_at),
  };
}

/** 列某用户的全部设备（最近使用的在前）。 */
async function listDevices(client, userId) {
  const r = await client.query(
    `SELECT id, device_id, device_name, last_used_at
       FROM user_devices
      WHERE user_id = $1
      ORDER BY last_used_at DESC, created_at ASC`,
    [userId],
  );
  return r.rows.map(toDevice);
}

/** 校验并规范化 device_id：必须是非空字符串（去首尾空白后长度 1..128）。 */
function normalizeDeviceId(raw) {
  if (typeof raw !== 'string') return null;
  const id = raw.trim();
  if (id.length === 0 || id.length > MAX_DEVICE_ID_LEN) return null;
  return id;
}

/** 规范化可选的 device_name：非字符串 → null；超长截断。 */
function normalizeDeviceName(raw) {
  if (typeof raw !== 'string') return null;
  const name = raw.trim();
  if (name.length === 0) return null;
  return name.slice(0, MAX_DEVICE_NAME_LEN);
}

/**
 * POST /auth/verify
 *
 * 请求体：{ device_id: string, device_name?: string }
 * 注意：不要求 base_version —— 这不是乐观锁更新语义，而是「登记/刷新设备」的动作端点。
 *
 * @returns {Promise<{status:number, body:object}>}
 */
async function verifyDevice(pool, authUserId, body) {
  const deviceId = normalizeDeviceId(body?.device_id);
  if (!deviceId) {
    return fail('invalid_device_id', 400, { message: 'device_id 必须是非空字符串（最长 128 字符）' });
  }
  const deviceName = normalizeDeviceName(body?.device_name);

  return withTransaction(pool, async (client) => {
    // 先锁住该用户行：同一账号的并发验证在这里串行，后面的设备计数才可靠。
    const userRes = await client.query(
      `SELECT id, license_expires_at,
              (license_expires_at IS NOT NULL AND license_expires_at > now()) AS license_valid
         FROM users
        WHERE id = $1 AND deleted_at IS NULL
        FOR UPDATE`,
      [authUserId],
    );
    const user = userRes.rows[0];
    if (!user) {
      return fail('not_found', 404, { message: '用户不存在' });
    }
    const expiresAt = iso(user.license_expires_at);
    if (!user.license_valid) {
      return fail('license_expired', 403, {
        message: '许可已过期，请联系管理员',
        license_expires_at: expiresAt,
      });
    }

    // 已登记的设备：只刷新最后使用时间（重复验证不占新名额）。
    const existing = await client.query(
      `UPDATE user_devices
          SET last_used_at = now()
        WHERE user_id = $1 AND device_id = $2
       RETURNING id, device_id, device_name, last_used_at`,
      [authUserId, deviceId],
    );
    if (existing.rows.length === 0) {
      // 新设备：先数当前设备数，再决定是否放行。
      const countRes = await client.query(
        'SELECT COUNT(*)::int AS n FROM user_devices WHERE user_id = $1',
        [authUserId],
      );
      const count = countRes.rows[0]?.n ?? 0;
      if (count >= MAX_DEVICES) {
        const devices = await listDevices(client, authUserId);
        return fail('device_limit_exceeded', 409, {
          message: `每账号最多 ${MAX_DEVICES} 台设备，请先删除一台不再使用的设备`,
          devices,
          max: MAX_DEVICES,
        });
      }
      await client.query(
        `INSERT INTO user_devices (user_id, device_id, device_name)
         VALUES ($1, $2, $3)`,
        [authUserId, deviceId, deviceName],
      );
    }

    const devices = await listDevices(client, authUserId);
    return ok({
      license_expires_at: expiresAt,
      device_count: devices.length,
      devices,
    });
  });
}

/**
 * GET /auth/verify-status —— 当前用户的许可 + 设备列表（只读，便于前端调试与设备管理页）。
 * @returns {Promise<{status:number, body:object}>}
 */
async function verifyStatus(pool, authUserId) {
  const userRes = await pool.query(
    `SELECT id, license_expires_at,
            (license_expires_at IS NOT NULL AND license_expires_at > now()) AS license_valid
       FROM users
      WHERE id = $1 AND deleted_at IS NULL`,
    [authUserId],
  );
  const user = userRes.rows[0];
  if (!user) {
    return fail('not_found', 404, { message: '用户不存在' });
  }
  const devices = await listDevices(pool, authUserId);
  return ok({
    license_expires_at: iso(user.license_expires_at),
    license_valid: user.license_valid === true,
    device_count: devices.length,
    max: MAX_DEVICES,
    devices,
  });
}

/**
 * DELETE /user-devices/:id —— 只能删自己名下的设备。
 * 别人的设备与不存在的设备一样返回 404（不泄漏「这个 id 存在」）。
 * @returns {Promise<{status:number, body:object}>}
 */
async function deleteDevice(pool, authUserId, deviceRowId) {
  if (!UUID_RE.test(String(deviceRowId ?? ''))) {
    return fail('not_found', 404, { resource: 'user_devices', id: deviceRowId });
  }
  const deleted = await pool.query(
    `DELETE FROM user_devices
      WHERE id = $1 AND user_id = $2
      RETURNING id, device_id, device_name`,
    [deviceRowId, authUserId],
  );
  if (deleted.rows.length === 0) {
    return fail('not_found', 404, { resource: 'user_devices', id: deviceRowId });
  }
  return ok({ deleted: true });
}

/**
 * 路由匹配。
 *   ['auth','verify']            POST
 *   ['auth','verify-status']     GET
 *   ['user-devices', <uuid>]     DELETE
 *
 * @param {string} method
 * @param {string[]} seg
 * @param {object} ctx { pool, authUserId, body, ... }
 * @returns {Promise<{status:number, body:object}>|null}
 */
export function match(method, seg, ctx) {
  const isVerify = method === 'POST' && seg.length === 2 && seg[0] === 'auth' && seg[1] === 'verify';
  const isStatus = method === 'GET' && seg.length === 2 && seg[0] === 'auth' && seg[1] === 'verify-status';
  const isDeleteDevice = method === 'DELETE' && seg.length === 2 && seg[0] === 'user-devices';
  if (!isVerify && !isStatus && !isDeleteDevice) return null;

  const { pool, authUserId, body } = ctx;
  // 无 token / token 不对：401（TOKENS 未配置时 authUserId 为 undefined，同样 401）。
  if (!authUserId) {
    return fail('unauthorized', 401, { message: '需要有效的 Bearer Token' });
  }

  return (async () => {
    if (isVerify) return verifyDevice(pool, authUserId, body);
    if (isStatus) return verifyStatus(pool, authUserId);
    return deleteDevice(pool, authUserId, seg[1]);
  })();
}
