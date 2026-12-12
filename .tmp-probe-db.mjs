import { createPool } from "./server/db/pool.mjs";
const pool = createPool();
const q = async (sql, p) => (await pool.query(sql, p)).rows;
try {
  console.log("import_batches:", JSON.stringify(await q("SELECT to_regclass('public.import_batches') AS t")));
  console.log("hidden tbl:", JSON.stringify(await q("SELECT to_regclass('public.question_hidden') AS t")));
  console.log("cols:", JSON.stringify(await q("SELECT column_name FROM information_schema.columns WHERE table_name='questions' AND column_name IN ('batch_id','import_filename','imported_at','owner_user_id','question_type','is_subjective')")));
  console.log("users:", JSON.stringify(await q("SELECT id, nickname FROM users ORDER BY created_at LIMIT 10")));
  console.log("ib fks:", JSON.stringify(await q("SELECT conname, pg_get_constraintdef(oid) d FROM pg_constraint WHERE conrelid='import_batches'::regclass")));
} finally { await pool.end(); }
