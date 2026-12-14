-- 题路 TillRoad · 迁移 0009 回滚：验证门禁（许可有效期） + 设备管理
--
-- 回滚顺序与建表相反：先 Drop 表、再 Drop 列；全部 IF EXISTS，重复执行不报错。
--
-- ★ 数据丢失说明（有意为之）：
--   · user_devices 整表删除 —— 各设备登记记录消失；用户下次验证按新设备重新登记。
--   · users.license_expires_at 整列删除 —— 许可到期时间消失；重跑 0009 时
--     `WHERE license_expires_at IS NULL` 的回填会把所有用户重新设为 now() + 1 year。
--   · 现有业务表（questions / defect_tickets / mock_exams ...）不受影响。

DROP INDEX IF EXISTS idx_ud_user;

DROP TABLE IF EXISTS user_devices;

ALTER TABLE users DROP COLUMN IF EXISTS license_expires_at;
