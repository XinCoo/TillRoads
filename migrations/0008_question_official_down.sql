-- 题路 TillRoad · 迁移 0008 回滚：题库「官方题 vs 私有题」标记
--
-- 回滚顺序：先索引后列（与其它 down 脚本同形，例如 0007_import_batch_down.sql）。
-- 全部 IF EXISTS，重复执行不会报错。
--
-- ★ 数据丢失说明（这是有意为之，不是 bug）：
--   本 down 会删掉 questions.is_official 整列 —— 「哪些题是官方题」这个判断随之消失，
--   回滚后列表端点的 scope=official / mine / all 无法再区分（服务端代码需同版本回退）。
--   题目本体、归属（owner_user_id）、软删状态都不受影响：
--   官方题的判定可以按 owner_user_id IS NULL 重新推导出来，重跑 0008 即可恢复。
--
-- ★ 先删索引再删列：DROP COLUMN 本身会连带删掉建在该列上的索引，
--   但显式 DROP INDEX 让脚本在「列已被手工删掉但索引还在」的半途状态也能幂等通过。

DROP INDEX IF EXISTS idx_q_official;

ALTER TABLE questions DROP COLUMN IF EXISTS is_official;
