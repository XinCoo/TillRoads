-- 题路 TillRoad · 迁移 0008：题库「官方题 vs 私有题」标记
--
-- 为什么需要这一轮：
--   m17431 之后 questions 用 owner_user_id 区分「公共题（NULL）」与「用户私有题（非 NULL）」，
--   但列表端点的可见性口径是「公共题 + 自己的题」混在一起返回的。
--   题库页的默认语义要改成「只看官方题」：全站题库是运营维护的那批题，
--   用户自己导入/录入的题只在「我的题」里出现。
--   每次查询都写 `owner_user_id IS NULL` 既啰嗦又不利索引，所以加一个显式标记列。
--
-- 设计取舍：
--   1) 用冗余布尔列 is_official，而不是把「官方」永远等价成 owner_user_id IS NULL。
--      理由：① 它是列表页的主路径过滤条件，布尔列 + 部分索引比 IS NULL 判断更直白；
--            ② 「官方」是**可见性**概念，owner_user_id 是**归属**概念 —— 将来出现
--               「由管理员账号维护、owner 非空」的官方题时，只翻这个标记即可，
--               不必回头改所有查询；
--            ③ 两者硬绑成一个表达式，会让后续每一种「官方题怎么来的」都要动 SQL。
--   2) 加列的同时回填：owner_user_id IS NULL 的历史数据与 seed 数据一律视为官方题
--      （这些正是 m17431 之前全站共用的那批题），owner_user_id 非空的是用户私有题。
--      回填条件写成 `is_official IS DISTINCT FROM (owner_user_id IS NULL)`，
--      只更新真正不一致的行 —— 重复执行时匹配 0 行，结果完全一致（幂等）。
--   3) 部分索引只覆盖「官方题 + 未软删」：题库页默认列表就是这条查询。
--      私有题的查询走已有的 idx_q_owner 部分索引，两条路径互不干扰。
--   4) 列 NOT NULL DEFAULT false：加列时 PG 11+ 只改目录不重写表，
--      老数据先拿到 false，再由下面的回填语句纠正，避免 NOT NULL 与回填顺序打架。
--
-- 幂等：ADD COLUMN IF NOT EXISTS / CREATE INDEX IF NOT EXISTS；
--       回填是自比较 UPDATE，重复执行不产生额外写入。

ALTER TABLE questions
  ADD COLUMN IF NOT EXISTS is_official boolean NOT NULL DEFAULT false;

-- ---- 1. 回填：公共题（owner 为空）即官方题 ----
-- 只动结果不一致的行：第二次执行时 WHERE 不成立，受影响行数为 0。
UPDATE questions
   SET is_official = (owner_user_id IS NULL)
 WHERE is_official IS DISTINCT FROM (owner_user_id IS NULL);

-- ---- 2. 官方题列表的部分索引 ----
-- 题库页默认列表 = `WHERE is_official AND deleted_at IS NULL ORDER BY created_at DESC`，
-- 这条索引正好覆盖；只索引官方且未删的行，索引体积只跟官方题库规模相关。
-- 名字沿用既有 idx_q_ 前缀风格（idx_q_hash / idx_q_kn / idx_q_sub / idx_q_owner / idx_q_batch）。
CREATE INDEX IF NOT EXISTS idx_q_official
  ON questions(created_at DESC)
  WHERE is_official = true AND deleted_at IS NULL;

COMMENT ON COLUMN questions.is_official IS '官方题标记：true = 全站可见的官方题库；false = 用户私有题（由 owner_user_id 归属）';
