-- 题路 TillRoad · 迁移 0009：验证门禁（许可有效期） + 设备管理（每账号最多 3 台）
--
-- 为什么需要这一轮（m53225）：
--   App 采用「本地唯一 + 每日验证」：平时使用不要求联网，云端只负责 token 验证与许可管理。
--   许可有效期挂在 users 上；每台通过验证的设备登记在 user_devices，上限 3 台。
--
-- 设计要点：
--   1) license_expires_at 放在 users（一个账号一份许可），NULL 表示未开通/已过期口径由
--      端点判断（本迁移只回填已有用户为 now() + 1 year，保证升级后不把老用户挡在门外）。
--   2) user_devices 的 (user_id, device_id) 唯一：同一台设备重复验证只刷新 last_used_at，
--      不占新名额。device_id 是客户端生成的 UUID（shared_preferences 持久化）。
--   3) 外键 REFERENCES users(id)：删用户前需先清设备（或由 delete-user 逻辑处理）。
--   4) 只加列/加表，不动任何现有业务表；幂等（IF NOT EXISTS / 回填 WHERE IS NULL）。
--
-- 幂等：ADD COLUMN IF NOT EXISTS / CREATE TABLE IF NOT EXISTS / CREATE INDEX IF NOT EXISTS；
--       回填只匹配 license_expires_at IS NULL 的行，重复执行不再更新。

ALTER TABLE users
  ADD COLUMN IF NOT EXISTS license_expires_at timestamptz;

-- ---- 1. 回填：已有用户一律先给 1 年有效期（只补 NULL，不覆盖已设置的到期时间） ----
UPDATE users
   SET license_expires_at = now() + interval '1 year'
 WHERE license_expires_at IS NULL;

COMMENT ON COLUMN users.license_expires_at IS '许可有效期：NULL 或 < now() 视为过期（POST /auth/verify 返回 403 license_expired）';

-- ---- 2. 每账号最多 3 台已登记设备 ----
CREATE TABLE IF NOT EXISTS user_devices (
  id            uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  user_id       uuid NOT NULL REFERENCES users(id),
  device_id     text NOT NULL,
  device_name   text,
  last_used_at  timestamptz NOT NULL DEFAULT now(),
  created_at    timestamptz NOT NULL DEFAULT now(),
  UNIQUE (user_id, device_id)
);

-- 按用户列设备（GET /auth/verify-status、DELETE 前的归属校验、计数）走这条索引。
CREATE INDEX IF NOT EXISTS idx_ud_user ON user_devices(user_id);
